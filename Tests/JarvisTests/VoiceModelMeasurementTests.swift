@preconcurrency import CoreML
import FluidAudio
import Foundation
import XCTest
@testable import JarvisCore

/// Measurements behind two voice decisions. They need models on disk and the system voice, and
/// take minutes, so they only run when asked:
///
/// - Smart Turn: does the end-of-turn model ever end an utterance at a pause in the middle of a
///   sentence, and how much sooner does it commit after the last word? Compares today's timing,
///   the previous rule, an alternative and the shipped policy. Set `BENSON_MEASURE_SMART_TURN=bundled`
///   (or a folder holding smart_turn.mlmodelc).
/// - Parakeet v2 against Ultra (v3 family) on English: word error rate (with and without screen
///   words), latency and memory. Set `BENSON_MEASURE_PARAKEET=v2` or `ultra` and
///   `BENSON_MEASURE_MODELS_DIR=<folder>` (the model is downloaded there if missing). Run each model
///   in its own process so the memory figures do not mix.
///
/// Speech is the voice regression corpus read by the system voice (`say`), with the corpus pauses
/// inserted as real silence. `BENSON_MEASURE_VOICES` picks the voices (default "Samantha").
/// Run with an optimized build, for example
/// `swift test -c release -Xswiftc -enable-testing --filter VoiceModelMeasurementTests`.
final class VoiceModelMeasurementTests: XCTestCase {

    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private var voices: [String] {
        (env["BENSON_MEASURE_VOICES"] ?? "Samantha")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func loadCorpus() throws -> VoiceRegressionHarness.Corpus {
        let url = VoiceLexicon.repoSharedDirectory.appendingPathComponent(VoiceRegressionHarness.corpusFileName)
        return try VoiceRegressionHarness.decodeCorpus(Data(contentsOf: url))
    }

    private func scratchDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("benson-measure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The corpus text with each pause longer than a normal word gap spoken as real silence.
    static func spokenText(for utterance: VoiceRegressionHarness.Corpus.Utterance) -> String {
        let words = utterance.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var parts: [String] = []
        for (idx, word) in words.enumerated() {
            parts.append(word)
            if idx < words.count - 1, idx < utterance.gapsMs.count, utterance.gapsMs[idx] > 150 {
                parts.append("[[slnc \(utterance.gapsMs[idx])]]")
            }
        }
        return parts.joined(separator: " ")
    }

    private static func median(_ values: [Int]) -> Int {
        VoiceRegressionHarness.percentile(values.sorted(), 0.5)
    }

    private static func p90(_ values: [Int]) -> Int {
        VoiceRegressionHarness.percentile(values.sorted(), 0.9)
    }

    // MARK: - Smart Turn

    /// Minimal Smart Turn predictor with the same input and output contract as the app's worker.
    final class SmartTurnPredictor: @unchecked Sendable {
        let model: MLModel
        let input: MLMultiArray

        init(modelURL: URL) throws {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .cpuAndNeuralEngine
            model = try MLModel(contentsOf: modelURL, configuration: cfg)
            input = try MLMultiArray(shape: [1, NSNumber(value: SmartTurnController.windowSamples)], dataType: .float32)
        }

        func predict(_ audio: ArraySlice<Float>) -> Float? {
            let window = SmartTurnController.buildPaddedWindow(from: Array(audio))
            let ptr = input.dataPointer.assumingMemoryBound(to: Float.self)
            window.withUnsafeBufferPointer { src in
                if let base = src.baseAddress { ptr.update(from: base, count: window.count) }
            }
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["audio": input]),
                  let out = try? model.prediction(from: provider),
                  let prob = out.featureValue(for: "probability")?.multiArrayValue,
                  prob.count >= 1 else { return nil }
            let value = prob[0].floatValue
            return value.isFinite ? min(1, max(0, value)) : nil
        }
    }

    /// How a Smart Turn verdict is applied, so the shipped policy can be compared with the alternatives.
    enum SmartTurnRule: String, CaseIterable {
        /// The rule before this change: a confident verdict could shorten the hold after "to", "the"
        /// or "and", and a low one stretched any utterance to at least 1.1 s.
        case previous
        /// Connector guard and the five-word minimum, but a low verdict still lengthens the wait.
        case guardAndMinimumWords
        /// The shipped policy, `SmartTurnController.targetSilenceMs`: the same guards, and a verdict
        /// only ever shortens the wait.
        case shipped

        func evaluates(_ partial: String) -> Bool {
            switch self {
            case .previous: return true
            case .guardAndMinimumWords: return partial.split(whereSeparator: { $0.isWhitespace }).count >= SmartTurnController.minimumWordsToJudge
            case .shipped: return SmartTurnController.judges(partial: partial)
            }
        }

        func target(baseMs: Int, probability: Float, partial: String) -> Int {
            let trailing = WakeAndSTTManager.hasTrailingContinuationWord(partial)
            let adjusted = Int(SmartTurnController.adjustedSilenceMs(baseMs: Double(baseMs), probability: probability).rounded())
            switch self {
            case .previous:
                return (trailing && probability < 0.72) ? max(baseMs, adjusted) : adjusted
            case .guardAndMinimumWords:
                return trailing ? max(baseMs, adjusted) : adjusted
            case .shipped:
                return SmartTurnController.targetSilenceMs(baseMs: baseMs, probability: probability, partial: partial)
            }
        }

        func extendsFallback(probability: Float, partial: String) -> Bool {
            switch self {
            case .previous: return probability < 0.30
            case .guardAndMinimumWords: return probability < 0.30 && evaluates(partial)
            case .shipped: return false
            }
        }
    }

    struct EndpointRun {
        /// Audio-clock time of the commit, or nil if the utterance never committed.
        var commitAt: Double?
        /// Audio-clock end of the last speech before the commit (where the final pause began).
        var lastSpeechAt: Double?
        var textAtCommit: String = ""
        var reason: String = ""
        var smartTurnCalls: Int = 0
        var smartTurnMs: [Int] = []
        var probabilities: [Float] = []
    }

    /// Replays the live endpoint decision (`WakeAndSTTManager.handleAcousticSilence`, the fallback
    /// silence timer and the Smart Turn pass) on the audio clock in 10 ms steps.
    static func simulateEndpoint(
        samples: [Float],
        partials: [VoiceRegressionHarness.TimedPartial],
        smartTurn: SmartTurnPredictor?,
        rule: SmartTurnRule = .shipped,
        lexicon: VoiceLexicon.Resolved
    ) -> EndpointRun {
        let sampleRate = 16_000
        let step = 0.01
        let frame = sampleRate / 100
        var peak: Float = 0
        for s in samples { peak = max(peak, abs(s)) }
        let floor = max(0.004, peak * 0.04)
        func isSpeech(at t: Double) -> Bool {
            let start = Int(t * Double(sampleRate))
            guard start + frame <= samples.count else { return false }
            var sum: Float = 0
            for i in start..<(start + frame) { sum += samples[i] * samples[i] }
            return (sum / Float(frame)).squareRoot() > floor
        }

        let context = VoiceEndpointPolicy.Context(usingEarlybird: true)
        let minSinceTextMs = lexicon.endpoint.earlybird.minSinceTextMs
        var run = EndpointRun()
        var partialIdx = 0
        var latestText = ""
        var latestNorm = ""
        var lastTextChangeAt = 0.0
        var backstopDeadline: Double?
        var speechActive = false
        var lastSpeechAt = 0.0
        var stToken = 0
        var stEvaluatedToken = -1
        var stPending: (startedAt: Double, resultAt: Double, prob: Float?)?
        var stLastProb: Float?

        let total = Double(samples.count) / Double(sampleRate)
        var t = 0.0
        while t < total {
            defer { t += step }
            while partialIdx < partials.count, partials[partialIdx].time <= t {
                let text = partials[partialIdx].text.trimmingCharacters(in: .whitespacesAndNewlines)
                partialIdx += 1
                let norm = WakeAndSTTManager.normalizeForTimerComparison(text)
                if !norm.isEmpty, norm != latestNorm {
                    latestNorm = norm
                    latestText = text
                    lastTextChangeAt = t
                    backstopDeadline = t + Double(VoiceEndpointPolicy.fallbackSilenceMs(for: text, lexicon: lexicon)) / 1000
                }
            }
            if isSpeech(at: t) {
                if speechActive, t - lastSpeechAt >= 0.16 {
                    // `handleSpeechResumed`: a new pause gets its own Smart Turn pass.
                    stToken += 1
                    stEvaluatedToken = -1
                    stPending = nil
                    stLastProb = nil
                }
                speechActive = true
                lastSpeechAt = t + step
                continue
            }
            guard speechActive, !latestText.isEmpty else { continue }
            let silenceMs = Int(((t - lastSpeechAt) * 1000).rounded())
            if let deadline = backstopDeadline, t >= deadline {
                run.commitAt = t
                run.lastSpeechAt = lastSpeechAt
                run.textAtCommit = latestText
                run.reason = "fallback timer"
                return run
            }
            if let pending = stPending, t >= pending.resultAt {
                stPending = nil
                stLastProb = pending.prob
                if let prob = pending.prob, rule.extendsFallback(probability: prob, partial: latestText) {
                    let base = Double(VoiceEndpointPolicy.fallbackSilenceMs(for: latestText, lexicon: lexicon))
                    backstopDeadline = t + max(base, 1600) / 1000
                }
            }
            var target = VoiceEndpointPolicy.targetSilenceMs(for: latestText, context: context, lexicon: lexicon)
            if let smartTurn, silenceMs >= 180, rule.evaluates(latestText) {
                if stEvaluatedToken != stToken, stPending == nil {
                    stEvaluatedToken = stToken
                    let end = min(samples.count, Int(t * Double(sampleRate)))
                    let start = max(0, end - SmartTurnController.windowSamples)
                    let began = CFAbsoluteTimeGetCurrent()
                    let prob = smartTurn.predict(samples[start..<end])
                    let ms = Int(((CFAbsoluteTimeGetCurrent() - began) * 1000).rounded())
                    run.smartTurnCalls += 1
                    run.smartTurnMs.append(ms)
                    if let prob { run.probabilities.append(prob) }
                    stPending = (t, t + Double(ms) / 1000, prob)
                }
                if let prob = stLastProb {
                    target = rule.target(baseMs: target, probability: prob, partial: latestText)
                }
            }
            let sinceTextMs = Int(((t - lastTextChangeAt) * 1000).rounded())
            let pendingMs = stPending.map { Int(((t - $0.startedAt) * 1000).rounded()) } ?? 0
            if silenceMs >= target, sinceTextMs >= minSinceTextMs, stPending == nil || pendingMs >= 120 {
                run.commitAt = t
                run.lastSpeechAt = lastSpeechAt
                run.textAtCommit = latestText
                run.reason = stLastProb.map { String(format: "silence %d ms, smart turn %.2f", silenceMs, $0) } ?? "silence \(silenceMs) ms"
                return run
            }
        }
        return run
    }

    func testSmartTurnEndpointMeasurement() throws {
        guard let dirPath = env["BENSON_MEASURE_SMART_TURN"], !dirPath.isEmpty else {
            throw XCTSkip("Set BENSON_MEASURE_SMART_TURN=bundled (or a folder holding smart_turn.mlmodelc)")
        }
        var modelURL = dirPath == "bundled"
            ? SmartTurnController.repoModelDirectory
            : URL(fileURLWithPath: dirPath, isDirectory: true)
        if modelURL.lastPathComponent != "smart_turn.mlmodelc" {
            modelURL.appendPathComponent("smart_turn.mlmodelc", isDirectory: true)
        }
        for rel in SmartTurnController.modelRelativeFiles {
            let file = modelURL.deletingLastPathComponent().appendingPathComponent(rel)
            XCTAssertTrue(try SmartTurnController.verifyFileSHA256(at: file, relativePath: rel), "\(rel) must match the pinned hash")
        }
        let predictor = try SmartTurnPredictor(modelURL: modelURL)
        _ = predictor.predict(ArraySlice([Float](repeating: 0, count: 16_000)))

        let earlybird = try EarlybirdModel(directory: VoiceLexicon.repoSharedDirectory
            .deletingLastPathComponent()
            .appendingPathComponent("Earlybird", isDirectory: true))
        let corpus = try loadCorpus()
        let lexicon = VoiceLexicon.Resolved(.builtIn, preferredLanguages: ["en-US"])
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let trailing = [Float](repeating: 0, count: 16_000 * 3)

        struct Row {
            let voice: String
            let id: String
            let kind: String
            let speechEnd: Double
            let base: EndpointRun
            let rules: [SmartTurnRule: EndpointRun]
        }
        var rows: [Row] = []
        for voice in voices {
            for utterance in corpus.utterances {
                guard let speech = VoiceRegressionHarness.synthesize(Self.spokenText(for: utterance), voice: voice, directory: scratch) else {
                    XCTFail("could not synthesize \(utterance.id) with \(voice)")
                    continue
                }
                let samples = speech + trailing
                let speechEnd = VoiceRegressionHarness.speechEndSeconds(in: speech)
                let partials = VoiceRegressionHarness.streamPartials(model: earlybird, samples: samples, dormantWakeBias: nil)
                let base = Self.simulateEndpoint(samples: samples, partials: partials, smartTurn: nil, lexicon: lexicon)
                var runs: [SmartTurnRule: EndpointRun] = [:]
                for rule in SmartTurnRule.allCases {
                    runs[rule] = Self.simulateEndpoint(samples: samples, partials: partials, smartTurn: predictor, rule: rule, lexicon: lexicon)
                }
                rows.append(Row(voice: voice, id: utterance.id, kind: utterance.kind, speechEnd: speechEnd, base: base, rules: runs))
            }
        }

        func delayMs(_ run: EndpointRun, _ end: Double) -> Int? {
            guard let at = run.commitAt, at >= end else { return nil }
            return Int(((at - end) * 1000).rounded())
        }
        func isEarly(_ run: EndpointRun, _ end: Double) -> Bool {
            guard let at = run.commitAt else { return false }
            return at < end
        }
        let kinds = ["complete", "deictic", "instant", "midPause", "thinkingPause", "contentPause"]
        let noPauseKinds: Set<String> = ["complete", "deictic", "instant"]

        var lines: [String] = ["Smart Turn endpoint measurement (voices: \(voices.joined(separator: ", ")), \(rows.count) utterances)"]
        func summarize(_ label: String, _ pick: (Row) -> EndpointRun) {
            lines.append("\(label):")
            for kind in kinds {
                let group = rows.filter { $0.kind == kind }
                guard !group.isEmpty else { continue }
                let cuts = group.filter { isEarly(pick($0), $0.speechEnd) }.count
                let delays = group.compactMap { delayMs(pick($0), $0.speechEnd) }
                let slower = group.filter { row in
                    guard let d = delayMs(pick(row), row.speechEnd), let b = delayMs(row.base, row.speechEnd) else { return false }
                    return d > b + 20
                }.count
                lines.append(
                    "  \(kind): n=\(group.count), cut mid-sentence \(cuts), commit after last word p50 \(Self.median(delays)) ms, "
                        + "p90 \(Self.p90(delays)) ms, slower than without Smart Turn \(slower)"
                )
            }
            let noPause = rows.filter { noPauseKinds.contains($0.kind) }.compactMap { delayMs(pick($0), $0.speechEnd) }
            lines.append("  no pause inside (complete, deictic, instant): p50 \(Self.median(noPause)) ms, p90 \(Self.p90(noPause)) ms")
        }
        summarize("Without Smart Turn (today's timing)") { $0.base }
        for rule in SmartTurnRule.allCases {
            summarize("Smart Turn, \(rule.rawValue) rule") { $0.rules[rule]! }
        }
        let inference = rows.flatMap { $0.rules[.previous]!.smartTurnMs }
        lines.append("Smart Turn inference: p50 \(Self.median(inference)) ms, p90 \(Self.p90(inference)) ms, calls \(inference.count)")

        let shipped: (Row) -> EndpointRun = { $0.rules[.shipped]! }
        for row in rows where isEarly(shipped(row), row.speechEnd) != isEarly(row.base, row.speechEnd) {
            let s = shipped(row)
            lines.append(
                "  cut differs \(row.voice)/\(row.id) [\(row.kind)]: without \(isEarly(row.base, row.speechEnd) ? "\"\(row.base.textAtCommit)\" (\(row.base.reason))" : "no cut"); "
                    + "shipped rule \(isEarly(s, row.speechEnd) ? "\"\(s.textAtCommit)\" (\(s.reason))" : "no cut")"
            )
        }
        for row in rows {
            let previous = row.rules[.previous]!
            let probs = previous.probabilities.map { String(format: "%.2f", $0) }.joined(separator: " ")
            let cells = ([row.base] + SmartTurnRule.allCases.map { row.rules[$0]! }).map { delayMs($0, row.speechEnd).map(String.init) ?? "cut" }
            lines.append("  \(row.voice)/\(row.id) [\(row.kind)] delay without/previous/guardAndMinimumWords/shipped \(cells.joined(separator: " / ")) ms, probabilities \(probs)")
        }
        let report = lines.joined(separator: "\n")
        print(report)
        if let out = env["BENSON_MEASURE_OUT"], !out.isEmpty {
            try report.write(toFile: out + "/smart-turn.txt", atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Parakeet v2 against Ultra

    /// Lowercased words with punctuation removed and spelled numbers turned into digits, so
    /// "line twelve" and "line 12" count as the same words.
    static func normalizedWords(_ text: String) -> [String] {
        let numbers: [String: String] = [
            "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
            "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12",
            "thirteen": "13", "fourteen": "14", "fifteen": "15", "twenty": "20", "thirty": "30",
            "forty": "40", "fifty": "50", "hundred": "100"
        ]
        var cleaned = text.lowercased()
        // "$50" is "50 dollars"; "lo-fi" and "e-mail" are one word either way.
        cleaned = cleaned.replacingOccurrences(of: #"\$(\d+)"#, with: "$1 dollar", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: "-", with: "")
        let scalars = cleaned.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" { return Character(scalar) }
            return " "
        }
        return String(scalars)
            .split(separator: " ")
            .map { word -> String in
                var w = String(word)
                if w == "dollars" { w = "dollar" }
                if w == "okay" { w = "ok" }
                return numbers[w] ?? w
            }
            .filter { !$0.isEmpty }
    }

    /// Word-level Levenshtein distance.
    static func wordErrors(reference: [String], hypothesis: [String]) -> Int {
        if reference.isEmpty { return hypothesis.count }
        if hypothesis.isEmpty { return reference.count }
        var prev = Array(0...hypothesis.count)
        for i in 1...reference.count {
            var cur = [i] + [Int](repeating: 0, count: hypothesis.count)
            for j in 1...hypothesis.count {
                let cost = reference[i - 1] == hypothesis[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            prev = cur
        }
        return prev[hypothesis.count]
    }

    /// Names in the corpus that the screen would show for the command (app, site, contact, place),
    /// passed as screen words the way the app passes window titles and on-screen labels.
    static let screenNames: [String: String] = [
        "youtube": "YouTube", "github": "GitHub", "safari": "Safari", "spotify": "Spotify",
        "slack": "Slack", "lisbon": "Lisbon", "sarah": "Sarah", "amazon": "Amazon", "marvel": "Marvel",
        "numbers": "Numbers", "notes": "Notes", "lofi": "Lofi", "benson": "Benson"
    ]

    func testParakeetEnglishComparison() async throws {
        guard let which = env["BENSON_MEASURE_PARAKEET"], let base = env["BENSON_MEASURE_MODELS_DIR"],
              !which.isEmpty, !base.isEmpty else {
            throw XCTSkip("Set BENSON_MEASURE_PARAKEET=v2|ultra and BENSON_MEASURE_MODELS_DIR")
        }
        let choice: ParakeetModelChoice = which == "ultra" ? .multilingualUltra : .englishV2
        let version = ParakeetLocalSTT.asrVersion(for: choice)
        let folder = AsrModels.defaultCacheDirectory(for: version).lastPathComponent
        let modelDir = URL(fileURLWithPath: base, isDirectory: true).appendingPathComponent(folder, isDirectory: true)

        let corpus = try loadCorpus()
        var references: [String] = []
        func add(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.normalizedWords(trimmed).count >= 2,
                  !references.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
            references.append(trimmed)
        }
        corpus.wakePositives.filter { $0.speak != false }.forEach { add($0.text) }
        corpus.wakeNegatives.filter { $0.speak != false }.forEach { add($0.text) }
        corpus.utterances.forEach { add($0.text) }
        corpus.sideConversation.forEach { add($0) }
        corpus.openMicCommands.forEach { add($0) }

        // Speech first, so the memory figures below are the model's alone.
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        var clips: [(voice: String, text: String, samples: [Float])] = []
        for voice in voices {
            for text in references {
                if let samples = VoiceRegressionHarness.synthesize(text, voice: voice, directory: scratch) {
                    clips.append((voice, text, samples))
                }
            }
        }
        XCTAssertFalse(clips.isEmpty, "the system voice produced no speech")

        let before = ProcessMemorySnapshot.current()
        let loadStart = CFAbsoluteTimeGetCurrent()
        let models = try await AsrModels.downloadAndLoad(to: modelDir, version: version)
        let manager = AsrManager(config: .default, models: models)
        let loadSeconds = CFAbsoluteTimeGetCurrent() - loadStart
        let loaded = ProcessMemorySnapshot.current()

        func transcribe(_ samples: [Float]) async throws -> (String, Int) {
            var state = try TdtDecoderState(decoderLayers: version.decoderLayers)
            let began = CFAbsoluteTimeGetCurrent()
            let result = try await manager.transcribe(samples, decoderState: &state)
            return (result.text, Int(((CFAbsoluteTimeGetCurrent() - began) * 1000).rounded()))
        }
        // Warm-up (first Neural Engine call compiles and caches).
        _ = try await transcribe(clips[0].samples)

        var plainErrors = 0
        var plainWords = 0
        var vocabErrors = 0
        var latencies: [Int] = []
        var vocabLatencies: [Int] = []
        var exactPlain = 0
        var exactVocab = 0
        var nameMisses = 0
        var nameMissesVocab = 0
        var names = 0
        var lines: [String] = []
        for clip in clips {
            let reference = Self.normalizedWords(clip.text)
            let (plain, ms) = try await transcribe(clip.samples)
            latencies.append(ms)
            let plainWordsOut = Self.normalizedWords(plain)
            let errors = Self.wordErrors(reference: reference, hypothesis: plainWordsOut)
            plainErrors += errors
            plainWords += reference.count
            if errors == 0 { exactPlain += 1 }

            // Screen words: the same names the app would pass for this screen, plus the app's own list.
            let spokenNames = reference.compactMap { Self.screenNames[$0] }
            names += spokenNames.count
            nameMisses += spokenNames.filter { !plainWordsOut.contains($0.lowercased()) }.count
            var vocabText = plain
            if version.isV3Family {
                let terms = ParakeetLocalSTT.buildCustomVocabulary(
                    wakeWord: "Benson",
                    memorySnippet: nil,
                    frontmostApp: nil,
                    extraTerms: spokenNames + ["Calendar", "Finder", "Messages", "Photos"]
                )
                await manager.setCustomVocabulary(terms)
                let (biased, vms) = try await transcribe(clip.samples)
                await manager.setCustomVocabulary([])
                vocabText = biased
                vocabLatencies.append(vms)
            }
            let vocabWords = Self.normalizedWords(vocabText)
            let vErrors = Self.wordErrors(reference: reference, hypothesis: vocabWords)
            vocabErrors += vErrors
            if vErrors == 0 { exactVocab += 1 }
            nameMissesVocab += spokenNames.filter { !vocabWords.contains($0.lowercased()) }.count
            if errors > 0 || vErrors > 0 {
                lines.append("  \(clip.voice): \"\(clip.text)\" -> \"\(plain)\"\(version.isV3Family ? " | with screen words: \"\(vocabText)\"" : "")")
            }
        }
        // Peak while transcribing.
        let after = ProcessMemorySnapshot.current()

        func mb(_ bytes: UInt64?) -> String {
            guard let bytes else { return "?" }
            return String(format: "%.0f MB", Double(bytes) / 1_048_576)
        }
        func delta(_ a: UInt64?, _ b: UInt64?) -> UInt64? {
            guard let a, let b else { return nil }
            return a >= b ? a - b : 0
        }
        var report: [String] = []
        report.append("Parakeet \(choice.shortName) on English (\(clips.count) clips, voices \(voices.joined(separator: ", ")), \(references.count) sentences)")
        report.append(String(format: "  word error rate: %.1f%% (%d errors in %d words), sentences exactly right: %d of %d",
                             Double(plainErrors) * 100 / Double(max(1, plainWords)), plainErrors, plainWords, exactPlain, clips.count))
        report.append("  names misheard: \(nameMisses) of \(names)")
        if version.isV3Family {
            report.append(String(format: "  with screen words: word error rate %.1f%% (%d errors), exactly right %d, names misheard %d of %d",
                                 Double(vocabErrors) * 100 / Double(max(1, plainWords)), vocabErrors, exactVocab, nameMissesVocab, names))
            report.append("  latency with screen words: p50 \(Self.median(vocabLatencies)) ms, p90 \(Self.p90(vocabLatencies)) ms")
        }
        report.append("  latency per clip: p50 \(Self.median(latencies)) ms, p90 \(Self.p90(latencies)) ms")
        let durations = clips.map { Int((Double($0.samples.count) / 16.0).rounded()) }
        report.append("  clip length: p50 \(Self.median(durations)) ms")
        report.append(String(format: "  load (download excluded when cached): %.1f s", loadSeconds))
        report.append("  memory after load: footprint +\(mb(delta(loaded?.footprintBytes, before?.footprintBytes))), "
                      + "resident +\(mb(delta(loaded?.residentBytes, before?.residentBytes))); "
                      + "after transcribing: footprint +\(mb(delta(after?.footprintBytes, before?.footprintBytes))), "
                      + "resident +\(mb(delta(after?.residentBytes, before?.residentBytes))), "
                      + "footprint peak \(mb(after?.footprintPeakBytes))")
        report.append(contentsOf: lines)
        let text = report.joined(separator: "\n")
        print(text)
        if let out = env["BENSON_MEASURE_OUT"], !out.isEmpty {
            try text.write(toFile: out + "/parakeet-\(which).txt", atomically: true, encoding: .utf8)
        }
        await manager.cleanup()
    }
}
