@preconcurrency import AVFoundation
import Accelerate
import FluidAudio
import Foundation
import XCTest
@testable import JarvisCore

/// Where words get lost between the microphone and the command Benson acts on (the speech tests).
///
/// The same speech is run two ways and every intermediate text is written out:
///
/// 1. The owner's push-to-talk dictation recipe: raw samples at the device rate from key-down to
///    key-up, FluidAudio's resampler, Parakeet TDT v2 on the whole utterance, no confidence gate.
/// 2. Benson's path: the tap's AVAudioConverter (default quality) in 1024-frame buffers, the 85 Hz
///    high-pass, the RMS voice activity detector and speech-onset cursor, Earlybird streaming and
///    wake detection, the ring-buffer pre-roll (`markCommandStart`), Smart Turn endpointing, the
///    reply mute window, Parakeet with the app's gain control, wake-word text trimming, and the
///    Earlybird-first rules (`next`, and the >= 0.96 gate on benson-fast-accurate).
///
/// `AudioRequestBox` and the commit path are private to `WakeAndSTTManager`, so their cursor,
/// conversion and gate logic is mirrored here line for line; every other decision calls the
/// app's own functions. Silero is not loaded: its 256 ms chunks only make the onset later, which
/// the pre-roll already covers.
///
///     BENSON_EVAL_DIR=TestData/stt-eval      manifest.json from scripts/stt_eval/prepare_data.py (required)
///     BENSON_DIAG_MODEL=v2 | ultra | both    the Parakeet model (both: v2 for every stage, then Ultra on Benson's windows)
///     BENSON_DIAG_SCENARIOS=ptt,wake,followup,reply200,replyfix200   ("name@voices+owner" limits one to some sources)
///     BENSON_DIAG_SOURCES=voices,vctk,edacc,owner
///     BENSON_DIAG_VOICE_SENTENCES=o,c                  system-voice sentences: o = commands.json, om/c/d/i/t/m/x = corpus
///     BENSON_DIAG_OUT=<file.jsonl>
///
/// Run outside any sandbox (the system voice and the Neural Engine are system services).
final class VoicePipelineDiagnosisTests: XCTestCase {

    private var env: [String: String] { ProcessInfo.processInfo.environment }

    static let wakeWord = "benson"
    /// DarianTTSPlayer keeps the microphone muted this long after a reply's audio ends.
    static let replyEchoTailMs = 360

    struct Scenario {
        let name: String
        /// "Benson, <command>" while dormant.
        let wake: Bool
        /// Hold-to-talk: key-down 150 ms before speech, key-up 250 ms after it.
        let ptt: Bool
        /// The user starts this long after Benson's spoken reply ends (nil: no reply just before).
        let replyGapMs: Int?
        /// The fix: the ring keeps recording through the echo tail, so pre-roll can reach the reply's end.
        let keepTail: Bool

        /// Sources this scenario runs on (nil: all), from "name@voices+owner".
        var sources: Set<String>? = nil

        static func parse(_ spec: String) -> Scenario? {
            let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
            guard var scenario = parseName(parts[0]) else { return nil }
            if parts.count == 2 { scenario.sources = Set(parts[1].split(separator: "+").map(String.init)) }
            return scenario
        }

        static func parseName(_ name: String) -> Scenario? {
            switch name {
            case "ptt": return Scenario(name: name, wake: false, ptt: true, replyGapMs: nil, keepTail: false)
            case "wake": return Scenario(name: name, wake: true, ptt: false, replyGapMs: nil, keepTail: false)
            case "followup": return Scenario(name: name, wake: false, ptt: false, replyGapMs: nil, keepTail: false)
            default:
                if name.hasPrefix("replyfix"), let gap = Int(name.dropFirst(8)) {
                    return Scenario(name: name, wake: false, ptt: false, replyGapMs: gap, keepTail: true)
                }
                if name.hasPrefix("reply"), let gap = Int(name.dropFirst(5)) {
                    return Scenario(name: name, wake: false, ptt: false, replyGapMs: gap, keepTail: false)
                }
                return nil
            }
        }
    }

    struct StageRecord: Encodable {
        var model: String
        var clip: String
        var group: String
        var scenario: String
        var ref: String
        var stages: [String: String] = [:]
        var refined: [String: Bool] = [:]
        var earlybirdMinConf: Double?
        var speechStart: Double = 0
        var speechEnd: Double = 0
        var windowStart: Double = 0
        var windowEnd: Double = 0
        var activationAt: Double?
        var commitAt: Double?
        var commitReason: String = ""
        var onsetLostMs: Int = 0
        var tailLostMs: Int = 0
        var wakeEndSec: Double?
        var error: String?
    }

    // MARK: - Test

    func testPipelineStages() async throws {
        guard let dirPath = env["BENSON_EVAL_DIR"], !dirPath.isEmpty,
              let which = env["BENSON_DIAG_MODEL"], ["v2", "ultra", "both"].contains(which) else {
            throw XCTSkip("Set BENSON_EVAL_DIR and BENSON_DIAG_MODEL=v2|ultra|both (see the speech tests)")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        let manifest = try JSONDecoder().decode(EvalManifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        let scenarios = (env["BENSON_DIAG_SCENARIOS"] ?? "ptt,wake,followup,reply200,reply300,replyfix300")
            .split(separator: ",").compactMap { Scenario.parse(String($0)) }
        let sources = Set((env["BENSON_DIAG_SOURCES"] ?? "voices,vctk,edacc,owner").split(separator: ",").map(String.init))
        let limit = env["BENSON_EVAL_LIMIT"].flatMap { Int($0) }
        let voicePrefixes = (env["BENSON_DIAG_VOICE_SENTENCES"] ?? "o,c,d,i,t,m,x").split(separator: ",").map(String.init)
        let outPath = env["BENSON_DIAG_OUT"] ?? dir.appendingPathComponent("results/pipeline-\(which).jsonl").path
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: outPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try JSONLWriter(path: outPath)

        setvbuf(stdout, nil, _IOLBF, 0)
        let perGroup = env["BENSON_DIAG_EDACC_PER_GROUP"].flatMap { Int($0) }
        var seenPerGroup: [String: Int] = [:]
        var clips = manifest.clips.filter { clip in
            guard clip.lang == "en", sources.contains(clip.source), clip.core == true else { return false }
            if clip.source == "voices" { return Self.isCommandSentence(clip.id, prefixes: voicePrefixes) }
            if clip.source == "edacc", let perGroup {
                seenPerGroup[clip.group, default: 0] += 1
                return seenPerGroup[clip.group]! <= perGroup
            }
            return true
        }
        if let limit { clips = Array(clips.prefix(limit)) }

        let lexicon = VoiceLexicon.Resolved(.builtIn, preferredLanguages: ["en-US"])
        let earlybird = try EarlybirdModel(directory: VoiceLexicon.repoSharedDirectory
            .deletingLastPathComponent().appendingPathComponent("Earlybird", isDirectory: true))
        var smartTurnURL = SmartTurnController.repoModelDirectory
        if smartTurnURL.lastPathComponent != "smart_turn.mlmodelc" {
            smartTurnURL.appendPathComponent("smart_turn.mlmodelc", isDirectory: true)
        }
        let smartTurn = try? VoiceModelMeasurementTests.SmartTurnPredictor(modelURL: smartTurnURL)

        // "both": every stage with v2, then (one model at a time) Ultra on the same Benson windows.
        let version: AsrModelVersion = which == "ultra" ? .ultra : .v2
        let modelsBase = env["BENSON_EVAL_MODELS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? dir.deletingLastPathComponent().appendingPathComponent("models", isDirectory: true)
        func loadRunner(_ version: AsrModelVersion) async throws -> ParakeetRunner {
            let modelDir = modelsBase.appendingPathComponent(AsrModels.defaultCacheDirectory(for: version).lastPathComponent, isDirectory: true)
            let models = try await AsrModels.downloadAndLoad(to: modelDir, version: version)
            let runner = ParakeetRunner(manager: AsrManager(config: .default, models: models), version: version)
            _ = try? await runner.transcribe([Float](repeating: 0, count: 16_000))
            return runner
        }
        let parakeet = try await loadRunner(version)
        var records: [StageRecord] = []
        var pending: [(index: Int, job: PendingRefine)] = []

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("benson-diag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        print("pipeline: \(which), \(clips.count) clips, scenarios \(scenarios.map(\.name))")
        for (idx, clip) in clips.enumerated() {
            guard let bare = Self.nativeAudio(for: clip, wake: false, dir: dir, scratch: scratch) else { continue }
            // Scenario-independent: the dictation recipe and Benson's conversion on the same key-down..key-up span.
            var shared: [String: String] = [:]
            let span = Self.pttSpan(bare)
            do {
                let pttSlice = Array(bare.samples[span.start..<span.end])
                let recipe16k = try AudioConverter().resample(pttSlice, from: bare.rate)
                shared["recipe"] = try await parakeet.transcribe(recipe16k).text
                let app16k = AppCapture.convert(native: pttSlice, rate: bare.rate)
                shared["appCapture"] = try await parakeet.transcribe(app16k.map { Float($0) / 32_768 }).text
                shared["appCaptureAGC"] = try await parakeet.transcribe(ParakeetLocalSTT.pcm16ToFloat(app16k)).text
            } catch {
                shared["error"] = error.localizedDescription
            }

            for scenario in scenarios {
                if let only = scenario.sources, !only.contains(clip.source) { continue }
                if scenario.wake, clip.source != "voices", !clip.ref.lowercased().hasPrefix("benson") { continue }
                if !scenario.wake, clip.ref.lowercased().hasPrefix("benson") { continue }
                let audio: NativeAudio
                if scenario.wake, clip.source == "voices" {
                    guard let a = Self.nativeAudio(for: clip, wake: true, dir: dir, scratch: scratch) else { continue }
                    audio = a
                } else {
                    audio = bare
                }
                var record = StageRecord(model: which, clip: clip.id, group: clip.group, scenario: scenario.name, ref: Self.commandReference(clip.ref))
                for (k, v) in shared { record.stages[k] = v }
                do {
                    if let job = try await simulate(audio: audio, clip: clip, scenario: scenario, earlybird: earlybird, smartTurn: smartTurn,
                                                    parakeet: parakeet, lexicon: lexicon, record: &record) {
                        pending.append((records.count, job))
                    }
                } catch {
                    record.error = error.localizedDescription
                }
                writer.write(record)
                if which == "both" { records.append(record) }
            }
            if idx % 20 == 0 { print("pipeline: \(which) \(idx)/\(clips.count)") }
        }
        await parakeet.manager.cleanup()

        if which == "both" {
            print("pipeline: Ultra on \(pending.count) windows")
            let ultraWriter = try JSONLWriter(path: outPath.replacingOccurrences(of: ".jsonl", with: "-ultra.jsonl"))
            let ultra = try await loadRunner(.ultra)
            for (index, job) in pending {
                do {
                    let floats = ParakeetLocalSTT.pcm16ToFloat(job.snapshot)
                    let raw = try await ultra.transcribe(floats, screenWords: job.screen).text
                    let cleaned = TranscriptHelpers.cleanRefinedTranscript(raw, wakeWord: Self.wakeWord, capturedViaWakeWord: job.viaWake)
                    let plain = try await ultra.transcribe(floats).text
                    records[index].stages["ultraWindow"] = raw
                    records[index].stages["ultraWindowClean"] = cleaned
                    records[index].stages["ultraWindowNoScreenWords"] = TranscriptHelpers.cleanRefinedTranscript(
                        plain, wakeWord: Self.wakeWord, capturedViaWakeWord: job.viaWake)
                    records[index].stages["ultraFinalNext"] = job.refineNext
                        ? WakeAndSTTManager.selectBestRefinedTranscript(apple: job.ebCommand, refined: cleaned).text
                        : job.ebCommand
                    records[index].stages["ultraFinalGate96"] = job.refineGate
                        ? Self.gate96SelectBest(earlybird: job.ebCommand, refined: cleaned, earlybirdMinConfidence: job.minConf)
                        : job.ebCommand
                    records[index].stages["ultraFinalAlways"] = cleaned.isEmpty ? job.ebCommand : cleaned
                } catch {
                    records[index].error = "ultra: \(error.localizedDescription)"
                }
            }
            await ultra.manager.cleanup()
            for (index, _) in pending {
                let r = records[index]
                ultraWriter.write(UltraStages(clip: r.clip, scenario: r.scenario,
                                              stages: r.stages.filter { $0.key.hasPrefix("ultra") }, error: r.error))
            }
            ultraWriter.close()
        }
        writer.close()
        print("pipeline: wrote \(outPath)")
    }

    struct UltraStages: Encodable {
        var clip: String
        var scenario: String
        var stages: [String: String]
        var error: String?
    }

    /// What the Ultra pass needs to redo Benson's commit on the same window.
    struct PendingRefine {
        var snapshot: [Int16]
        var viaWake: Bool
        var ebCommand: String
        var minConf: Float?
        var refineNext: Bool
        var refineGate: Bool
        var screen: [String]
    }

    // MARK: - One utterance through Benson's path

    private func simulate(
        audio: NativeAudio, clip: EvalClip, scenario: Scenario, earlybird: EarlybirdModel,
        smartTurn: VoiceModelMeasurementTests.SmartTurnPredictor?, parakeet: ParakeetRunner,
        lexicon: VoiceLexicon.Resolved, record: inout StageRecord
    ) async throws -> PendingRefine? {
        let rate = audio.rate
        // Room before and after the speech, at the device rate.
        let lead = Int(rate * 1.2)
        let trail = Int(rate * 2.0)
        let speechStartNative = audio.speechStart
        let speechEndNative = audio.speechEnd
        var mic = AppCapture.roomTone(count: lead, rate: rate, seed: 1) + audio.samples + AppCapture.roomTone(count: trail, rate: rate, seed: 2)
        let speechStart = Double(lead + speechStartNative) / rate
        let speechEnd = Double(lead + speechEndNative) / rate
        record.speechStart = speechStart
        record.speechEnd = speechEnd

        // A reply mutes the microphone until replyEchoTailMs after its audio ends; nothing reaches the
        // ring buffer before that, and Earlybird and the onset tracker restart there.
        var floorSec = 0.0
        if let gap = scenario.replyGapMs {
            let replyEnd = speechStart - Double(gap) / 1000
            floorSec = scenario.keepTail ? replyEnd : replyEnd + Double(Self.replyEchoTailMs) / 1000
            floorSec = max(0, floorSec)
            let floorNative = Int(floorSec * rate)
            for i in 0..<min(floorNative, mic.count) { mic[i] = 0 }
        }

        // Capture: the tap's converter and high-pass, buffer by buffer, into the 16 kHz ring.
        let ring = AppCapture.convert(native: mic, rate: rate)
        let ringFloat = ring.map { Float($0) / 32_768 }
        let floorCursor = Int(floorSec * 16_000)

        // Onset tracker (RMS path of processVADAndEarlybirdLocked).
        let onsetCursor = AppCapture.firstOnsetCursor(ring: ring, from: floorCursor)

        // Earlybird from the floor (a reply unmute restarts its stream), dormant wake bias until the wake.
        // The app opens Earlybird's gate at the voice onset with 550 ms of pre-roll; a command keeps it fed.
        let gateStart = onsetCursor.map { max(floorCursor, $0 + 9_600 - 8_800 - 341) } ?? floorCursor
        let ebStart = scenario.ptt ? max(floorCursor, Int((speechStart - 0.15) * 16_000)) : gateStart
        let ebEnd = min(ringFloat.count, Int((speechEnd + 1.8) * 16_000))
        guard ebEnd > ebStart + 1_600 else {
            record.error = "no audio after the floor"
            return nil
        }
        let ebSamples = Array(ringFloat[ebStart..<ebEnd])
        let bias = scenario.wake ? WakeAndSTTManager.wakeBiasPhrase(for: Self.wakeWord, lexicon: lexicon) : nil
        let updates = Self.streamUpdates(model: earlybird, samples: ebSamples, wakeBias: bias, wakeWord: Self.wakeWord, lexicon: lexicon)
        let partials = updates.map { VoiceRegressionHarness.TimedPartial(time: $0.time, text: $0.text) }

        // Capture activation and the pre-roll cursor (activateCommandCapture + markCommandStart).
        var activationSec: Double?
        var initialCommand = ""
        var commandStartCursor: Int
        var commitSec: Double
        if scenario.ptt {
            let keyDown = speechStart - 0.15
            let keyUp = speechEnd + 0.25
            activationSec = keyDown
            // markFreshManualStart(0.20), then markCommandStart(1.5) clamps to that anchor.
            commandStartCursor = max(floorCursor, Int((keyDown - 0.20) * 16_000))
            commitSec = keyUp + 0.14
            record.commitReason = "key-up + 140 ms grace"
        } else {
            if scenario.wake {
                guard let trigger = VoiceRegressionHarness.wakeTrigger(partials: partials, wakeWord: Self.wakeWord, lexicon: lexicon) else {
                    record.error = "no wake"
                    record.stages["earlybird"] = updates.last?.text ?? ""
                    return nil
                }
                activationSec = Double(ebStart) / 16_000 + trigger.time
                if case .direct(let command) = WakeAndSTTManager.classifyDormantWake(in: trigger.text, wakeWord: Self.wakeWord, lexicon: lexicon) {
                    initialCommand = command
                }
            } else {
                guard let first = updates.first(where: { !WakeAndSTTManager.normalizeForTimerComparison($0.text).isEmpty }) else {
                    record.error = "no words"
                    return nil
                }
                activationSec = Double(ebStart) / 16_000 + first.time
                initialCommand = first.text
            }
            let words = initialCommand.split(whereSeparator: { $0.isWhitespace }).count
            let preRoll = words == 0 ? 1.5 : min(10.0, max(2.2, Double(words) * 0.45 + 1.8))
            commandStartCursor = Self.commandStartCursor(
                activationCursor: Int(activationSec! * 16_000), preRollSeconds: preRoll,
                onsetCursor: onsetCursor, floorCursor: floorCursor
            )
            // Endpoint on the audio clock of the Earlybird stream.
            let run = VoiceModelMeasurementTests.simulateEndpoint(
                samples: ebSamples, partials: partials, smartTurn: smartTurn, rule: .shipped, lexicon: lexicon
            )
            if let at = run.commitAt {
                commitSec = Double(ebStart) / 16_000 + at
                record.commitReason = run.reason
            } else {
                commitSec = Double(ebEnd) / 16_000
                record.commitReason = "no commit within 1.8 s of the last word"
            }
        }
        let commitCursor = min(ring.count, Int(commitSec * 16_000))
        record.activationAt = activationSec
        record.commitAt = commitSec
        record.windowStart = Double(commandStartCursor) / 16_000
        record.windowEnd = Double(commitCursor) / 16_000
        record.onsetLostMs = max(0, Int(((record.windowStart - speechStart) * 1000).rounded()))
        record.tailLostMs = max(0, Int(((speechEnd - record.windowEnd) * 1000).rounded()))
        guard commitCursor > commandStartCursor + 1_600 else {
            record.error = "empty window"
            return nil
        }

        // Parakeet on the snapshot, as transcribeOutcome runs it.
        let snapshot = Array(ring[commandStartCursor..<commitCursor])
        let floats = ParakeetLocalSTT.pcm16ToFloat(snapshot)
        let screen = clip.screen ?? []
        let raw = try await parakeet.transcribe(floats, screenWords: screen)
        let viaWake = scenario.wake
        let cleaned = TranscriptHelpers.cleanRefinedTranscript(raw.text, wakeWord: Self.wakeWord, capturedViaWakeWord: viaWake)
        record.stages["window"] = raw.text
        record.stages["windowClean"] = cleaned
        if version(parakeet) {
            let plain = try await parakeet.transcribe(floats)
            record.stages["windowNoScreenWords"] = TranscriptHelpers.cleanRefinedTranscript(plain.text, wakeWord: Self.wakeWord, capturedViaWakeWord: viaWake)
        }

        // Earlybird's own command text at the commit, and what each rule ships.
        let finalUpdate = updates.last(where: { Double(ebStart) / 16_000 + $0.time <= commitSec + 0.001 }) ?? updates.last
        let ebCommand = finalUpdate.map {
            WakeAndSTTManager.extractActiveCommand(fullText: $0.text, wakeWord: Self.wakeWord, capturedViaWakeWord: viaWake, baseline: "")
        } ?? ""
        record.stages["earlybird"] = ebCommand
        let minConf = finalUpdate?.minCommandWordConfidence(wakeWord: Self.wakeWord, capturedViaWakeWord: viaWake)
        record.earlybirdMinConf = minConf.map(Double.init)

        let refineNext = EarlybirdLocalSTT.shouldRefineWithParakeet(
            update: finalUpdate, commandText: ebCommand, wakeWord: Self.wakeWord, capturedViaWakeWord: viaWake
        )
        record.refined["next"] = refineNext
        record.stages["finalNext"] = refineNext
            ? WakeAndSTTManager.selectBestRefinedTranscript(apple: ebCommand, refined: cleaned).text
            : ebCommand
        let refineGate = Self.gate96ShouldRefine(update: finalUpdate, commandText: ebCommand, viaWake: viaWake)
        record.refined["gate96"] = refineGate
        record.stages["finalGate96"] = refineGate
            ? Self.gate96SelectBest(earlybird: ebCommand, refined: cleaned, earlybirdMinConfidence: minConf)
            : ebCommand
        // Proposed: Parakeet always runs on the whole final utterance; Earlybird is only the live preview.
        record.stages["finalAlways"] = cleaned.isEmpty ? ebCommand : cleaned

        // Wake-word trimming: cut the audio where Parakeet's own timings end the wake word, and nearby.
        if viaWake, let times = raw.wordTimes, let wakeIdx = Self.wakeWordIndex(in: raw.text) , wakeIdx < times.count {
            let wakeEnd = times[wakeIdx][1]
            record.wakeEndSec = wakeEnd
            for (label, shift) in [("trimAtWakeEnd", 0.0), ("trimEarly120", -0.12), ("trimLate150", 0.15)] {
                let cut = min(snapshot.count - 1_600, max(0, Int((wakeEnd + shift) * 16_000)))
                let rest = Array(snapshot[cut...])
                let text = try await parakeet.transcribe(ParakeetLocalSTT.pcm16ToFloat(rest), screenWords: screen).text
                record.stages[label] = text
                record.stages[label + "Clean"] = TranscriptHelpers.cleanRefinedTranscript(text, wakeWord: Self.wakeWord, capturedViaWakeWord: true)
            }
        }
        return PendingRefine(snapshot: snapshot, viaWake: viaWake, ebCommand: ebCommand, minConf: minConf,
                             refineNext: refineNext, refineGate: refineGate, screen: screen)
    }

    private func version(_ runner: ParakeetRunner) -> Bool { runner.version.isV3Family }

    // MARK: - Mirrors of private app logic

    /// AudioRequestBox.markCommandStart.
    static func commandStartCursor(activationCursor: Int, preRollSeconds: Double, onsetCursor: Int?, floorCursor: Int) -> Int {
        let preSamples = Int(max(1.2, preRollSeconds) * 16_000)
        let fallbackStart = max(0, activationCursor - preSamples)
        let candidate: Int
        if let onset = onsetCursor, onset > floorCursor, activationCursor - onset <= 16_000 * 10 {
            candidate = min(fallbackStart, onset)
        } else {
            candidate = fallbackStart
        }
        return max(floorCursor, candidate)
    }

    /// The confidence gate on benson-fast-accurate (82770ca): skip Parakeet when Earlybird's command
    /// words are all >= 0.96 and the text has no proper-noun, URL or number risk.
    static func gate96ShouldRefine(update: EarlybirdUpdate?, commandText: String, viaWake: Bool) -> Bool {
        let minConf = update?.minCommandWordConfidence(wakeWord: wakeWord, capturedViaWakeWord: viaWake) ?? 0
        if hasProperNounOrOOVRisk(commandText) { return true }
        if WakeAndSTTManager.shouldSkipCloudRefine(for: commandText) { return minConf < 0.98 }
        guard let update, !update.words.isEmpty else { return true }
        return minConf < 0.96
    }

    static func hasProperNounOrOOVRisk(_ commandText: String) -> Bool {
        let trimmed = commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("@") || trimmed.contains(".") || trimmed.contains("/") || trimmed.contains("_") || trimmed.contains("-") {
            return true
        }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) { return true }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let known: Set<String> = [
            "i", "i'm", "i'll", "i've", "i'd", "youtube", "google", "safari", "chrome", "brave", "finder", "mail", "notes",
            "calendar", "slack", "discord", "whatsapp", "messages", "spotify", "settings", "terminal", "github", "reddit", "amazon",
        ]
        for (idx, w) in words.enumerated() {
            let bare = w.trimmingCharacters(in: .punctuationCharacters)
            guard let first = bare.first else { continue }
            if idx > 0 && first.isUppercase && !known.contains(bare.lowercased()) { return true }
            if bare.count >= 14 { return true }
        }
        return false
    }

    /// selectBestRefinedTranscript as on benson-fast-accurate.
    static func gate96SelectBest(earlybird: String, refined: String, earlybirdMinConfidence: Float?) -> String {
        let r = refined.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = earlybird.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty else { return e }
        guard !e.isEmpty else { return r }
        if WakeAndSTTManager.looksLikeASRHallucinationLoop(e) { return r }
        if let c = earlybirdMinConfidence, c < 0.70 { return r }
        let ew = e.split(whereSeparator: { $0.isWhitespace }).count
        let rw = r.split(whereSeparator: { $0.isWhitespace }).count
        if ew >= 5 && Double(rw) < Double(ew) * 0.65 { return e }
        return r
    }

    // MARK: - Helpers

    struct NativeAudio {
        var samples: [Float]
        var rate: Double
        var speechStart: Int
        var speechEnd: Int
    }

    /// Corpus commands and commands.json sentences (not the wake mentions or side conversation).
    static func isCommandSentence(_ id: String, prefixes: [String]) -> Bool {
        guard let sid = id.split(separator: ":").last.map(String.init) else { return false }
        // "o01".. are commands.json, "om01".. the corpus open-mic commands, "c/d/i/t/m/x" its utterances.
        return prefixes.contains { p in
            p == "o" ? (sid.hasPrefix("o") && !sid.hasPrefix("om")) : sid.hasPrefix(p)
        }
    }

    static func commandReference(_ ref: String) -> String {
        if let rest = WakeAndSTTManager.stripLeadingWakeWord(in: ref, wakeWord: wakeWord), ref.lowercased().hasPrefix("benson") {
            return rest
        }
        return ref
    }

    /// Device-rate audio for a clip: voices are spoken again at 48 kHz ("Benson, " first for the wake
    /// scenario); recordings with a native-rate file use it; anything else is upsampled from 16 kHz.
    static func nativeAudio(for clip: EvalClip, wake: Bool, dir: URL, scratch: URL) -> NativeAudio? {
        var samples: [Float]?
        var rate = 48_000.0
        if clip.source == "voices", let voice = clip.speaker {
            let text = wake ? "Benson, " + clip.ref : clip.ref
            samples = say48k(text, voice: voice, scratch: scratch)
        } else if let native = clip.native, let data = try? Data(contentsOf: dir.appendingPathComponent(native)),
                  let pcm = VoiceRegressionHarness.pcm16Samples(fromWAV: data) {
            samples = pcm.map { Float($0) / 32_768 }
            rate = Double(clip.nativeRate ?? 48_000)
        } else if let s16 = EvalAudio.loadSamples(dir.appendingPathComponent(clip.path)) {
            samples = AppCapture.resample(s16, from: 16_000, to: 48_000)
        }
        guard let samples, samples.count > Int(rate * 0.3) else { return nil }
        let (start, end) = AppCapture.speechBounds(samples, rate: rate)
        return NativeAudio(samples: samples, rate: rate, speechStart: start, speechEnd: end)
    }

    static func say48k(_ text: String, voice: String, scratch: URL) -> [Float]? {
        let out = scratch.appendingPathComponent("say-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: out) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", voice, "-o", out.path, "--data-format=LEI16@48000", text]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0, let data = try? Data(contentsOf: out),
              let pcm = VoiceRegressionHarness.pcm16Samples(fromWAV: data) else { return nil }
        return pcm.map { Float($0) / 32_768 }
    }

    /// Key-down 150 ms before speech, key-up 250 ms after it.
    static func pttSpan(_ audio: NativeAudio) -> (start: Int, end: Int) {
        let start = max(0, audio.speechStart - Int(audio.rate * 0.15))
        let end = min(audio.samples.count, audio.speechEnd + Int(audio.rate * 0.25))
        return (start, max(start + 1, end))
    }

    static func streamUpdates(model: EarlybirdModel, samples: [Float], wakeBias: String?, wakeWord: String, lexicon: VoiceLexicon.Resolved) -> [EarlybirdUpdate] {
        let stream = model.makeStream(guessWords: 2)
        stream.setDormantWakeBias(phrase: wakeBias)
        var biased = wakeBias != nil
        var updates: [EarlybirdUpdate] = []
        let step = EarlybirdModel.stepSamples
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + step)
            for update in stream.feed(Array(samples[offset..<end])) {
                updates.append(update)
                // The app drops the dormant bias once a command is active.
                if biased, case .direct = WakeAndSTTManager.classifyDormantWake(in: update.text, wakeWord: wakeWord, lexicon: lexicon) {
                    stream.setDormantWakeBias(phrase: nil)
                    biased = false
                }
            }
            offset = end
        }
        updates.append(stream.finish())
        return updates
    }

    /// Index of the wake word among the words of a transcript (for Parakeet's word timings).
    static func wakeWordIndex(in text: String) -> Int? {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map { String($0) }
        for (i, w) in words.prefix(4).enumerated() where WakeAndSTTManager.matchesWakeToken(w, wakeWord: wakeWord, includeNearMisses: true) {
            return i
        }
        return nil
    }
}

// MARK: - Parakeet runner

final class ParakeetRunner: @unchecked Sendable {
    let manager: AsrManager
    let version: AsrModelVersion

    init(manager: AsrManager, version: AsrModelVersion) {
        self.manager = manager
        self.version = version
    }

    struct Output {
        var text: String
        var wordTimes: [[Double]]?
    }

    /// Screen words go through the app's vocabulary builder; only the v3 family uses them.
    func transcribe(_ samples: [Float], screenWords: [String]? = nil) async throws -> Output {
        if let screenWords, version.isV3Family {
            let terms = ParakeetLocalSTT.buildCustomVocabulary(wakeWord: "Benson", memorySnippet: nil, frontmostApp: nil, extraTerms: screenWords)
            await manager.setCustomVocabulary(terms)
        }
        var state = try TdtDecoderState(decoderLayers: version.decoderLayers)
        let result = try await manager.transcribe(samples, decoderState: &state)
        if screenWords != nil, version.isV3Family {
            await manager.setCustomVocabulary([])
        }
        return Output(text: result.text, wordTimes: SpeechEngineEvalTests.wordTimes(result.tokenTimings))
    }

    /// The whole result (token timings and confidences), with no decode-time vocabulary.
    func transcribeResult(_ samples: [Float]) async throws -> ASRResult {
        var state = try TdtDecoderState(decoderLayers: version.decoderLayers)
        return try await manager.transcribe(samples, decoderState: &state)
    }
}

// MARK: - Benson's capture path

enum AppCapture {
    private static let pcm16Format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    /// AudioRequestBox.append: AVAudioConverter at its default quality, fed one tap buffer at a time with the
    /// once-flag input block, then the 1-pole 85 Hz high-pass and rounding to Int16.
    static func convert(native: [Float], rate: Double, bufferFrames: Int = 1_024, highPass: Bool = true) -> [Int16] {
        let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: inFormat, to: pcm16Format) else { return [] }
        var out: [Int16] = []
        out.reserveCapacity(Int(Double(native.count) * 16_000 / rate) + 4_096)
        var prevIn: Float = 0
        var prevOut: Float = 0
        let hpAlpha: Float = 0.9677
        var offset = 0
        while offset < native.count {
            let n = min(bufferFrames, native.count - offset)
            let buffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(n))!
            buffer.frameLength = AVAudioFrameCount(n)
            native.withUnsafeBufferPointer { src in
                buffer.floatChannelData![0].update(from: src.baseAddress!.advanced(by: offset), count: n)
            }
            offset += n
            let needed = max(4_096, AVAudioFrameCount(ceil(Double(n) * 16_000 / rate)) + 64)
            let scratch = AVAudioPCMBuffer(pcmFormat: pcm16Format, frameCapacity: needed)!
            scratch.frameLength = scratch.frameCapacity
            let once = OnceFlag()
            var err: NSError?
            let status = converter.convert(to: scratch, error: &err) { _, outStatus in
                if once.done {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                once.done = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, err == nil, scratch.frameLength > 0, let int16Ptr = scratch.int16ChannelData?[0] else { continue }
            let count = Int(scratch.frameLength)
            var f = [Float](repeating: 0, count: count)
            var invScale: Float = 1.0 / 32_768.0
            var scaleUp: Float = 32_768.0
            var lo: Float = -32_768.0
            var hi: Float = 32_767.0
            f.withUnsafeMutableBufferPointer { fBuf in
                let fp = fBuf.baseAddress!
                vDSP_vflt16(int16Ptr, 1, fp, 1, vDSP_Length(count))
                vDSP_vsmul(fp, 1, &invScale, fp, 1, vDSP_Length(count))
                if highPass {
                    for i in 0..<count {
                        let raw = fp[i]
                        let hp = hpAlpha * (prevOut + raw - prevIn)
                        prevIn = raw
                        prevOut = hp
                        fp[i] = hp
                    }
                }
                vDSP_vsmul(fp, 1, &scaleUp, fp, 1, vDSP_Length(count))
                vDSP_vclip(fp, 1, &lo, &hi, fp, 1, vDSP_Length(count))
            }
            var chunk = [Int16](repeating: 0, count: count)
            f.withUnsafeBufferPointer { fBuf in
                chunk.withUnsafeMutableBufferPointer { iBuf in
                    vDSP_vfixr16(fBuf.baseAddress!, 1, iBuf.baseAddress!, 1, vDSP_Length(count))
                }
            }
            out += chunk
        }
        return out
    }

    /// One-shot high-quality resample (for 16 kHz sources that need a device-rate version).
    static func resample(_ x: [Float], from: Double, to: Double) -> [Float] {
        let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: from, channels: 1, interleaved: false)!
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: to, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else { return x }
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        let src = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(x.count))!
        src.frameLength = AVAudioFrameCount(x.count)
        x.withUnsafeBufferPointer { src.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
        let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(Double(x.count) * to / from) + 1_024)!
        let once = OnceFlag()
        var err: NSError?
        _ = converter.convert(to: out, error: &err) { _, status in
            if once.done { status.pointee = .endOfStream; return nil }
            once.done = true
            status.pointee = .haveData
            return src
        }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }

    /// Faint deterministic room noise (about -70 dBFS), so the level meter and VAD see a real floor.
    static func roomTone(count: Int, rate: Double, seed: UInt64) -> [Float] {
        var state = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Float(Int64(bitPattern: state >> 11) % 2_000) / 2_000.0) * 0.0005
        }
    }

    /// First and last 20 ms frame above the speech floor (as VoiceRegressionHarness.speechEndSeconds).
    static func speechBounds(_ x: [Float], rate: Double) -> (Int, Int) {
        let frame = max(1, Int(rate / 50))
        var peak: Float = 0
        for v in x { peak = max(peak, abs(v)) }
        let floor = max(0.004, peak * 0.04)
        var first: Int?
        var last = 0
        var start = 0
        while start + frame <= x.count {
            var sum: Float = 0
            for i in start..<(start + frame) { sum += x[i] * x[i] }
            if (sum / Float(frame)).squareRoot() > floor {
                if first == nil { first = start }
                last = start + frame
            }
            start += frame
        }
        return (first ?? 0, max(last, (first ?? 0) + frame))
    }

    /// The speech-onset cursor when the voice detector starts listening at `scanFrom` (the unmute after a reply)
    /// while the rings already hold audio back to `floor` (the recorded echo tail): the same RMS path, with the
    /// 600 ms pre-roll clamped at `floor` instead of `scanFrom`.
    static func firstOnsetCursor(ring: [Int16], scanFrom: Int, floor: Int, chunk: Int = 341) -> Int? {
        var ambient: Float = 0.0012
        var offset = scanFrom
        while offset < ring.count {
            let n = min(chunk, ring.count - offset)
            var sum: Float = 0
            for i in offset..<(offset + n) {
                let v = Float(ring[i]) / 32_768
                sum += v * v
            }
            let rms = (sum / Float(n)).squareRoot()
            offset += n
            if rms > WakeAndSTTManager.vadThresholds(ambientFloorRMS: ambient).onset {
                return max(floor, offset - 9_600)
            }
            ambient = WakeAndSTTManager.updatedAmbientFloorRMS(current: ambient, sampleRMS: rms, speechActive: false)
        }
        return nil
    }

    /// The speech-onset cursor of the RMS voice activity path (600 ms pre-roll), from the ring's floor.
    static func firstOnsetCursor(ring: [Int16], from floor: Int, chunk: Int = 341) -> Int? {
        var ambient: Float = 0.0012
        var active = false
        var offset = floor
        while offset < ring.count {
            let n = min(chunk, ring.count - offset)
            var sum: Float = 0
            for i in offset..<(offset + n) {
                let v = Float(ring[i]) / 32_768
                sum += v * v
            }
            let rms = (sum / Float(n)).squareRoot()
            let thresholds = WakeAndSTTManager.vadThresholds(ambientFloorRMS: ambient)
            let speech = active ? rms > thresholds.hold : rms > thresholds.onset
            offset += n
            if speech {
                return max(floor, offset - 9_600)
            }
            ambient = WakeAndSTTManager.updatedAmbientFloorRMS(current: ambient, sampleRMS: rms, speechActive: active)
            active = false
        }
        return nil
    }
}
