@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import XCTest
@testable import JarvisCore

/// Benson's speech pipeline after the fixes in the speech tests, on the same clips and scenarios as
/// `VoicePipelineDiagnosisTests`, so `scripts/stt_eval/score.py --fixed` can set it against Benson as it was
/// (the stt-eval run's `pipeline.jsonl`, "Benson today").
///
/// What changed, and how it is simulated here with the app's own code wherever it is not private:
/// - The speech engines hear the unprocessed converter output (no high-pass, no gain): `AppCapture.convert(highPass:
///   false)` and `ParakeetLocalSTT.pcm16ToFloat`.
/// - After a spoken reply the rings record the echo tail, so the pre-roll reaches back to the reply's end (plus the
///   50 ms output-latency guard); the voice detector and Earlybird still start at the unmute.
/// - The endpoint waits longer after a comma or a correction opener (`VoiceEndpointPolicy`, `SmartTurnController`,
///   replayed by `VoiceModelMeasurementTests.simulateEndpoint`), and speech that resumes within 1.5 s of a commit is
///   joined to the command (nothing irreversible runs that soon: the continuation holds the task).
/// - Parakeet v2 always hears the whole utterance, the wake word cut out of the audio where its own token timings
///   end it (`WakeWordAudioCut`, `TranscriptHelpers.cleanRefinedTranscript`). No Earlybird final, no screen words.
/// - Timing: the final pass starts 150 ms into the last pause and is reused at the commit; a joined command is heard
///   again at its commit. "End of speech to final text" is measured from the clip's real end of speech.
///
///     BENSON_EVAL_DIR=TestData/stt-eval
///     BENSON_FIXED_OUT=TestData/stt-eval/results/pipeline-fixed.jsonl
///     BENSON_DIAG_SCENARIOS="wake@voices+owner,followup@edacc+owner,reply200@voices+owner"
///     BENSON_DIAG_VOICE_SENTENCES=o,c
///
/// Run outside any sandbox (the system voice and the Neural Engine are system services).
final class FixedVoicePipelineTests: XCTestCase {

    private var env: [String: String] { ProcessInfo.processInfo.environment }
    static let wakeWord = "benson"
    /// The echo-tail guard: `AudioRequestBox.echoTailGuardSamples`.
    static let echoTailGuardSeconds = 0.05

    struct FixedRecord: Encodable {
        var clip: String
        var group: String
        var scenario: String
        var ref: String
        var final = ""
        var firstPass = ""
        var wakeCutSec: Double?
        var merged = 0
        var speechStart = 0.0
        var speechEnd = 0.0
        var windowStart = 0.0
        var windowEnd = 0.0
        var commitAt: Double?
        var commitReason = ""
        var onsetLostMs = 0
        var tailLostMs = 0
        var passMs = 0
        var endToFinalMs: Int?
        var minConf: Double?
        var error: String?
    }

    func testFixedPipeline() async throws {
        guard let dirPath = env["BENSON_EVAL_DIR"], !dirPath.isEmpty,
              let outPath = env["BENSON_FIXED_OUT"], !outPath.isEmpty else {
            throw XCTSkip("Set BENSON_EVAL_DIR and BENSON_FIXED_OUT (see the speech tests)")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        let manifest = try JSONDecoder().decode(EvalManifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        let scenarios = (env["BENSON_DIAG_SCENARIOS"] ?? "wake@voices+owner,followup@edacc+owner,reply200@voices+owner")
            .split(separator: ",").compactMap { VoicePipelineDiagnosisTests.Scenario.parse(String($0)) }
        let sources = Set((env["BENSON_DIAG_SOURCES"] ?? "voices,edacc,owner").split(separator: ",").map(String.init))
        let voicePrefixes = (env["BENSON_DIAG_VOICE_SENTENCES"] ?? "o,c").split(separator: ",").map(String.init)
        let limit = env["BENSON_EVAL_LIMIT"].flatMap { Int($0) }
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: outPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        // A rerun keeps what an earlier run of the same file already measured.
        var done = Set<String>()
        var kept = Data()
        if let existing = try? String(contentsOfFile: outPath, encoding: .utf8) {
            for line in existing.split(separator: "\n") where !line.isEmpty {
                guard let data = line.data(using: .utf8),
                      let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let clip = row["clip"] as? String, let scenario = row["scenario"] as? String else { continue }
                done.insert(clip + "|" + scenario)
                kept.append(data)
                kept.append(0x0A)
            }
        }
        let writer = try JSONLWriter(path: outPath)
        writer.writeRaw(kept)
        setvbuf(stdout, nil, _IOLBF, 0)

        let perGroup = env["BENSON_DIAG_EDACC_PER_GROUP"].flatMap { Int($0) }
        var seenPerGroup: [String: Int] = [:]
        var clips = manifest.clips.filter { clip in
            guard clip.lang == "en", sources.contains(clip.source), clip.core == true else { return false }
            if clip.source == "voices" { return VoicePipelineDiagnosisTests.isCommandSentence(clip.id, prefixes: voicePrefixes) }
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
        let modelsBase = env["BENSON_EVAL_MODELS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? dir.deletingLastPathComponent().appendingPathComponent("models", isDirectory: true)
        let modelDir = modelsBase.appendingPathComponent(AsrModels.defaultCacheDirectory(for: .v2).lastPathComponent, isDirectory: true)
        let models = try await AsrModels.downloadAndLoad(to: modelDir, version: .v2)
        let parakeet = ParakeetRunner(manager: AsrManager(config: .default, models: models), version: .v2)
        _ = try? await parakeet.transcribeResult([Float](repeating: 0, count: 16_000))

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("benson-fixed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        print("fixed pipeline: \(clips.count) clips, scenarios \(scenarios.map(\.name))")
        for (idx, clip) in clips.enumerated() {
            guard let bare = VoicePipelineDiagnosisTests.nativeAudio(for: clip, wake: false, dir: dir, scratch: scratch) else { continue }
            for scenario in scenarios {
                if let only = scenario.sources, !only.contains(clip.source) { continue }
                if scenario.ptt { continue }
                if scenario.wake, clip.source != "voices", !clip.ref.lowercased().hasPrefix("benson") { continue }
                if !scenario.wake, clip.ref.lowercased().hasPrefix("benson") { continue }
                if done.contains(clip.id + "|" + scenario.name) { continue }
                let audio: VoicePipelineDiagnosisTests.NativeAudio
                if scenario.wake, clip.source == "voices" {
                    guard let a = VoicePipelineDiagnosisTests.nativeAudio(for: clip, wake: true, dir: dir, scratch: scratch) else { continue }
                    audio = a
                } else {
                    audio = bare
                }
                var record = FixedRecord(clip: clip.id, group: clip.group, scenario: scenario.name,
                                         ref: VoicePipelineDiagnosisTests.commandReference(clip.ref))
                do {
                    try await simulateFixed(audio: audio, scenario: scenario, earlybird: earlybird, smartTurn: smartTurn,
                                            parakeet: parakeet, lexicon: lexicon, record: &record)
                } catch {
                    record.error = error.localizedDescription
                }
                writer.write(record)
            }
            if idx % 20 == 0 { print("fixed pipeline: \(idx)/\(clips.count)") }
        }
        await parakeet.manager.cleanup()
        writer.close()
        print("fixed pipeline: wrote \(outPath)")
    }

    private func simulateFixed(
        audio: VoicePipelineDiagnosisTests.NativeAudio,
        scenario: VoicePipelineDiagnosisTests.Scenario,
        earlybird: EarlybirdModel,
        smartTurn: VoiceModelMeasurementTests.SmartTurnPredictor?,
        parakeet: ParakeetRunner,
        lexicon: VoiceLexicon.Resolved,
        record: inout FixedRecord
    ) async throws {
        let rate = audio.rate
        let lead = Int(rate * 1.2)
        let trail = Int(rate * 2.0)
        var mic = AppCapture.roomTone(count: lead, rate: rate, seed: 1) + audio.samples + AppCapture.roomTone(count: trail, rate: rate, seed: 2)
        let speechStart = Double(lead + audio.speechStart) / rate
        let speechEnd = Double(lead + audio.speechEnd) / rate
        record.speechStart = speechStart
        record.speechEnd = speechEnd

        // A reply mutes the microphone while it plays. The echo tail after it is recorded (nothing listens to it);
        // the voice detector and Earlybird start at the unmute, 360 ms after the reply's end.
        var unmuteSec = 0.0
        var floorSec = 0.0
        if let gap = scenario.replyGapMs {
            let replyEnd = max(0, speechStart - Double(gap) / 1000)
            unmuteSec = replyEnd + Double(VoicePipelineDiagnosisTests.replyEchoTailMs) / 1000
            floorSec = replyEnd + Self.echoTailGuardSeconds
            let replyEndNative = Int(replyEnd * rate)
            for i in 0..<min(replyEndNative, mic.count) { mic[i] = 0 }
        }

        let ring = AppCapture.convert(native: mic, rate: rate)
        let ringFloat = ring.map { Float($0) / 32_768 }
        let recognitionRing = AppCapture.convert(native: mic, rate: rate, highPass: false)
        let unmuteCursor = Int(unmuteSec * 16_000)
        let floorCursor = Int(floorSec * 16_000)
        let onsetCursor = AppCapture.firstOnsetCursor(ring: ring, scanFrom: unmuteCursor, floor: floorCursor)

        // Earlybird's gate opens at the voice onset with 550 ms of pre-roll, never before the unmute.
        let gateStart = onsetCursor.map { max(unmuteCursor, $0 + 9_600 - 8_800 - 341) } ?? unmuteCursor
        let ebStart = gateStart
        let ebEnd = min(ringFloat.count, Int((speechEnd + 1.8) * 16_000))
        guard ebEnd > ebStart + 1_600 else {
            record.error = "no audio after the floor"
            return
        }
        let ebSamples = Array(ringFloat[ebStart..<ebEnd])
        let wakeWord = Self.wakeWord
        let bias = scenario.wake ? WakeAndSTTManager.wakeBiasPhrase(for: wakeWord, lexicon: lexicon) : nil
        let updates = VoicePipelineDiagnosisTests.streamUpdates(model: earlybird, samples: ebSamples, wakeBias: bias,
                                                                 wakeWord: wakeWord, lexicon: lexicon)
        let partials = updates.map { VoiceRegressionHarness.TimedPartial(time: $0.time, text: $0.text) }

        var activationSec: Double
        var initialCommand = ""
        if scenario.wake {
            guard let trigger = VoiceRegressionHarness.wakeTrigger(partials: partials, wakeWord: wakeWord, lexicon: lexicon) else {
                record.error = "no wake"
                return
            }
            activationSec = Double(ebStart) / 16_000 + trigger.time
            if case .direct(let command) = WakeAndSTTManager.classifyDormantWake(in: trigger.text, wakeWord: wakeWord, lexicon: lexicon) {
                initialCommand = command
            }
        } else {
            guard let first = updates.first(where: { !WakeAndSTTManager.normalizeForTimerComparison($0.text).isEmpty }) else {
                record.error = "no words"
                return
            }
            activationSec = Double(ebStart) / 16_000 + first.time
            initialCommand = first.text
        }
        let words = initialCommand.split(whereSeparator: { $0.isWhitespace }).count
        let preRoll = words == 0 ? 1.5 : min(10.0, max(2.2, Double(words) * 0.45 + 1.8))
        let commandStartCursor = VoicePipelineDiagnosisTests.commandStartCursor(
            activationCursor: Int(activationSec * 16_000), preRollSeconds: preRoll,
            onsetCursor: onsetCursor, floorCursor: floorCursor
        )

        // The endpoint, then any continuation that starts within 1.5 s of a commit.
        let run = VoiceModelMeasurementTests.simulateEndpoint(
            samples: ebSamples, partials: partials, smartTurn: smartTurn, rule: .shipped, lexicon: lexicon
        )
        var commitSec = Double(ebEnd) / 16_000
        var pauseStartSec = speechEnd
        if let at = run.commitAt {
            commitSec = Double(ebStart) / 16_000 + at
            pauseStartSec = Double(ebStart) / 16_000 + (run.lastSpeechAt ?? at)
            record.commitReason = run.reason
        } else {
            record.commitReason = "no commit within 1.8 s of the last word"
        }
        let speechFloor = Self.speechFloor(ringFloat)
        while record.merged < 3, run.commitAt != nil {
            guard let onset = Self.nextSpeechOnset(ringFloat, after: commitSec,
                                                   within: WakeAndSTTManager.continuationMergeWindowSeconds,
                                                   floor: speechFloor) else { break }
            let contStart = max(Int(commitSec * 16_000), Int((onset - 0.55) * 16_000))
            let contEnd = min(ringFloat.count, Int((speechEnd + 1.8) * 16_000))
            guard contEnd > contStart + 1_600 else { break }
            let contSamples = Array(ringFloat[contStart..<contEnd])
            let contUpdates = VoicePipelineDiagnosisTests.streamUpdates(model: earlybird, samples: contSamples, wakeBias: nil,
                                                                         wakeWord: wakeWord, lexicon: lexicon)
            guard contUpdates.contains(where: { !WakeAndSTTManager.normalizeForTimerComparison($0.text).isEmpty }) else { break }
            let contPartials = contUpdates.map { VoiceRegressionHarness.TimedPartial(time: $0.time, text: $0.text) }
            let contRun = VoiceModelMeasurementTests.simulateEndpoint(
                samples: contSamples, partials: contPartials, smartTurn: smartTurn, rule: .shipped, lexicon: lexicon
            )
            record.merged += 1
            if let at = contRun.commitAt {
                commitSec = Double(contStart) / 16_000 + at
                pauseStartSec = Double(contStart) / 16_000 + (contRun.lastSpeechAt ?? at)
                record.commitReason = "joined: " + contRun.reason
            } else {
                commitSec = Double(contEnd) / 16_000
                record.commitReason = "joined: no commit"
                break
            }
        }

        let commitCursor = min(recognitionRing.count, Int(commitSec * 16_000))
        record.commitAt = commitSec
        record.windowStart = Double(commandStartCursor) / 16_000
        record.windowEnd = Double(commitCursor) / 16_000
        record.onsetLostMs = max(0, Int(((record.windowStart - speechStart) * 1000).rounded()))
        record.tailLostMs = max(0, Int(((speechEnd - record.windowEnd) * 1000).rounded()))
        guard commitCursor > commandStartCursor + 1_600 else {
            record.error = "empty window"
            return
        }

        // This Mac's final pass, as `CommandTranscriber.localPass` runs it.
        let window = Array(recognitionRing[commandStartCursor..<commitCursor])
        let viaWake = scenario.wake
        var began = ContinuousClock.now
        let first = try await parakeet.transcribeResult(ParakeetLocalSTT.pcm16ToFloat(window))
        var passMs = CommandTranscriber.milliseconds(since: began)
        record.firstPass = first.text
        let firstWords = LocalTranscription.words(from: first.tokenTimings ?? [])
        var minConf = first.tokenTimings?.map(\.confidence).min()
        if let cut = WakeWordAudioCut.cutSamples(words: firstWords, wakeWord: wakeWord, clipSamples: window.count, leadingOnly: !viaWake) {
            record.wakeCutSec = Double(cut) / 16_000
            began = ContinuousClock.now
            let second = try await parakeet.transcribeResult(ParakeetLocalSTT.pcm16ToFloat(Array(window[cut...])))
            passMs += CommandTranscriber.milliseconds(since: began)
            record.final = TranscriptHelpers.cleanRefinedTranscript(second.text, wakeWord: wakeWord, capturedViaWakeWord: true)
            minConf = second.tokenTimings?.map(\.confidence).min()
        } else {
            record.final = TranscriptHelpers.cleanRefinedTranscript(first.text, wakeWord: wakeWord, capturedViaWakeWord: viaWake)
        }
        record.passMs = passMs
        record.minConf = minConf.map(Double.init)

        // A single command reuses the pass that started 150 ms into its last pause; a joined one is heard at commit.
        let finalReady: Double
        if record.merged == 0 {
            let passDone = pauseStartSec + Double(WakeAndSTTManager.finalPassStartSilenceMs) / 1000 + Double(passMs) / 1000
            finalReady = max(commitSec, passDone)
        } else {
            finalReady = commitSec + Double(passMs) / 1000
        }
        record.endToFinalMs = Int(((finalReady - speechEnd) * 1000).rounded())
    }

    // MARK: - The speech enhancer's effect on recognition

    struct EnhancerRecord: Encodable {
        var clip: String
        var ref: String
        var clean = ""
        var echoRaw = ""
        var echoEnhanced = ""
        var cleanEnhanced = ""
    }

    /// What the opt-in echo cancellation (LocalVQE) does to Parakeet v2's accuracy, on the system-voice commands:
    /// - clean: the command alone;
    /// - echoRaw: the command with another voice's sentence playing through the speakers (the far end, 30 and 45 ms
    ///   late at the microphone, at half and a quarter of its level), transcribed as recorded;
    /// - echoEnhanced: the same mix through LocalVQE with the far end as its reference, which is what recognition
    ///   gets while the enhancer is cancelling echo;
    /// - cleanEnhanced: the clean command through LocalVQE with a silent reference. The app never does this (with
    ///   nothing playing the enhancer passes the audio through), so it shows what that bypass is worth.
    ///
    ///     BENSON_EVAL_DIR=TestData/stt-eval BENSON_ENHANCER_OUT=TestData/stt-eval/results/enhancer.jsonl
    func testEchoCancellationEffectOnRecognition() async throws {
        guard let dirPath = env["BENSON_EVAL_DIR"], !dirPath.isEmpty,
              let outPath = env["BENSON_ENHANCER_OUT"], !outPath.isEmpty else {
            throw XCTSkip("Set BENSON_EVAL_DIR and BENSON_ENHANCER_OUT")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        let manifest = try JSONDecoder().decode(EvalManifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        let limit = env["BENSON_EVAL_LIMIT"].flatMap { Int($0) } ?? 120
        let clips = Array(manifest.clips.filter { clip in
            clip.lang == "en" && clip.source == "voices" && clip.core == true
                && VoicePipelineDiagnosisTests.isCommandSentence(clip.id, prefixes: ["o", "c"])
        }.prefix(limit))
        guard clips.count >= 2 else { throw XCTSkip("No system-voice clips in the manifest") }

        let modelsBase = env["BENSON_EVAL_MODELS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? dir.deletingLastPathComponent().appendingPathComponent("models", isDirectory: true)
        let v2Dir = modelsBase.appendingPathComponent(AsrModels.defaultCacheDirectory(for: .v2).lastPathComponent, isDirectory: true)
        let models = try await AsrModels.downloadAndLoad(to: v2Dir, version: .v2)
        let parakeet = ParakeetRunner(manager: AsrManager(config: .default, models: models), version: .v2)
        let config = SpeechEnhancerController.defaultConfig
        let fileName = ModelNames.LocalVQE.modelFile(variant: config.variant, chunk: config.chunk)
        let vqeModels = try await ModelHub.loadModels(
            .localVqe, modelNames: [fileName], directory: modelsBase, computeUnits: config.computeUnits,
            variant: ModelNames.LocalVQE.variantKey(variant: config.variant, chunk: config.chunk)
        )
        guard let vqeModel = vqeModels[fileName] else { throw XCTSkip("LocalVQE model missing") }
        let vqe = LocalVqeManager(config: config, model: vqeModel)
        let writer = try JSONLWriter(path: outPath)

        func text(_ samples: [Float]) async throws -> String {
            let pcm = EvalAudio.toPCM16(samples)
            return try await parakeet.transcribeResult(ParakeetLocalSTT.pcm16ToFloat(pcm)).text
        }
        for (i, clip) in clips.enumerated() {
            guard let near = EvalAudio.loadSamples(dir.appendingPathComponent(clip.path)) else { continue }
            // The far end: the next clip's sentence (another voice), looped to the command's length.
            let other = clips[(i + 7) % clips.count]
            guard let farSource = EvalAudio.loadSamples(dir.appendingPathComponent(other.path)), !farSource.isEmpty else { continue }
            var far = [Float](repeating: 0, count: near.count)
            for k in 0..<near.count { far[k] = farSource[k % farSource.count] }
            var mic = near
            for k in 0..<near.count {
                if k >= 480 { mic[k] += 0.5 * far[k - 480] }
                if k >= 720 { mic[k] += 0.25 * far[k - 720] }
            }
            var record = EnhancerRecord(clip: clip.id, ref: clip.ref)
            record.clean = try await text(near)
            record.echoRaw = try await text(mic)
            record.echoEnhanced = try await text(try await vqe.process(mic: mic, reference: far))
            record.cleanEnhanced = try await text(try await vqe.process(mic: near))
            writer.write(record)
            if i % 20 == 0 { print("enhancer: \(i)/\(clips.count)") }
        }
        await parakeet.manager.cleanup()
        writer.close()
    }

    /// The speech floor `simulateEndpoint` uses (4% of the peak, at least 0.004).
    static func speechFloor(_ samples: [Float]) -> Float {
        var peak: Float = 0
        for s in samples { peak = max(peak, abs(s)) }
        return max(0.004, peak * 0.04)
    }

    /// The first 10 ms frame above `floor` after `after` (seconds) and within `within` seconds of it.
    static func nextSpeechOnset(_ samples: [Float], after: Double, within: Double, floor: Float) -> Double? {
        let frame = 160
        var start = Int(after * 16_000)
        let end = min(samples.count - frame, Int((after + within) * 16_000))
        while start <= end {
            var sum: Float = 0
            for i in start..<(start + frame) { sum += samples[i] * samples[i] }
            if (sum / Float(frame)).squareRoot() > floor { return Double(start) / 16_000 }
            start += frame
        }
        return nil
    }
}
