@preconcurrency import AVFoundation
import Darwin
import FluidAudio
import Foundation
@preconcurrency import Speech
import XCTest
@testable import JarvisCore

/// Speech recognition comparison behind the speech tests: Parakeet v2, Parakeet Ultra (with and
/// without screen words) and Apple's SpeechTranscriber / DictationTranscriber (fixed en-US or the
/// speaker's own locale, with and without contextual strings), on the clips listed in
/// `TestData/stt-eval/manifest.json` (built by scripts/stt_eval/prepare_data.py).
///
/// Opt-in and slow; one engine per process so memory figures do not mix:
///
///     BENSON_EVAL_DIR=TestData/stt-eval          folder holding manifest.json (required)
///     BENSON_EVAL_ENGINE=parakeet-v2 | parakeet-ultra | apple-speech | apple-dictation
///     BENSON_EVAL_LOCALE=matched | en-US         Apple only: the speaker's region, or one fixed locale
///     BENSON_EVAL_CONTEXT=1                      Apple: pass the clip's screen words as contextual strings
///                                                (Parakeet Ultra always runs both passes)
///     BENSON_EVAL_CONDITIONS=clean,cafe10,cafe3,bt   noisy and Bluetooth-like conditions run on "core" clips
///     BENSON_EVAL_LANGS=en,es,...                optional language filter
///     BENSON_EVAL_SOURCES=voices,edacc,...       optional source filter
///     BENSON_EVAL_REALTIME=1                     Apple: feed audio in real time and time only the finalize
///     BENSON_EVAL_MODELS_DIR=TestData/models     where Parakeet is downloaded (default)
///     BENSON_EVAL_OUT=results/<name>.jsonl       one JSON line per clip, then a summary line
///
/// Run outside any sandbox (Apple's speech assets and the Neural Engine are system services), e.g.
/// `BENSON_EVAL_DIR=TestData/stt-eval BENSON_EVAL_ENGINE=parakeet-v2 swift test -j 2 --filter SpeechEngineEvalTests`.
final class SpeechEngineEvalTests: XCTestCase {

    private var env: [String: String] { ProcessInfo.processInfo.environment }

    func testEngineOnManifest() async throws {
        guard let dirPath = env["BENSON_EVAL_DIR"], !dirPath.isEmpty,
              let engine = env["BENSON_EVAL_ENGINE"], !engine.isEmpty else {
            throw XCTSkip("Set BENSON_EVAL_DIR and BENSON_EVAL_ENGINE (see the speech tests)")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        let manifest = try JSONDecoder().decode(EvalManifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        let conditions = (env["BENSON_EVAL_CONDITIONS"] ?? "clean").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        let langs = env["BENSON_EVAL_LANGS"].map { Set($0.split(separator: ",").map(String.init)) }
        let sources = env["BENSON_EVAL_SOURCES"].map { Set($0.split(separator: ",").map(String.init)) }
        let limit = env["BENSON_EVAL_LIMIT"].flatMap { Int($0) }
        let outPath = env["BENSON_EVAL_OUT"] ?? dir.appendingPathComponent("results/\(engine).jsonl").path
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: outPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try JSONLWriter(path: outPath)

        var clips = manifest.clips.filter { clip in
            (langs?.contains(clip.lang) ?? true) && (sources?.contains(clip.source) ?? true)
        }
        if let limit { clips = Array(clips.prefix(limit)) }
        let noise = manifest.noise?["cafe"].flatMap { EvalAudio.loadSamples(dir.appendingPathComponent($0)) }

        var jobs: [(clip: EvalClip, condition: String)] = []
        for clip in clips {
            for condition in conditions where condition == "clean" || clip.core == true {
                if condition.hasPrefix("cafe"), noise == nil { continue }
                jobs.append((clip, condition))
            }
        }
        print("stt-eval: \(engine), \(jobs.count) runs over \(clips.count) clips, conditions \(conditions)")

        switch engine {
        case "parakeet-v2", "parakeet-ultra":
            try await runParakeet(engine: engine, jobs: jobs, dir: dir, noise: noise, writer: writer)
        case "apple-speech", "apple-dictation":
            try await runApple(engine: engine, jobs: jobs, dir: dir, noise: noise, writer: writer)
        default:
            XCTFail("unknown engine \(engine)")
        }
        writer.close()
        print("stt-eval: wrote \(outPath)")
    }

    // MARK: - Parakeet

    private func runParakeet(engine: String, jobs: [(clip: EvalClip, condition: String)], dir: URL, noise: [Float]?, writer: JSONLWriter) async throws {
        let choice: ParakeetModelChoice = engine == "parakeet-v2" ? .englishV2 : .multilingualUltra
        let version = ParakeetLocalSTT.asrVersion(for: choice)
        let modelsBase = env["BENSON_EVAL_MODELS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? dir.deletingLastPathComponent().appendingPathComponent("models", isDirectory: true)
        let modelDir = modelsBase.appendingPathComponent(AsrModels.defaultCacheDirectory(for: version).lastPathComponent, isDirectory: true)
        // v2 is English only; the v3 family covers 25 European languages.
        let v3Languages: Set<String> = ["en", "es", "fr", "de", "pt", "it", "nl", "pl", "ru", "uk", "cs", "sk", "ro", "hu", "bg", "hr",
                                         "sl", "da", "sv", "fi", "et", "lv", "lt", "el", "mt"]
        let supported = jobs.filter { choice == .englishV2 ? $0.clip.lang == "en" : v3Languages.contains($0.clip.lang) }

        // Audio first, so the memory figures below are the model's alone.
        var prepared: [(clip: EvalClip, condition: String, pcm: [Int16])] = []
        for job in supported {
            guard let samples = EvalAudio.loadSamples(dir.appendingPathComponent(job.clip.path)) else { continue }
            let conditioned = EvalAudio.apply(job.condition, to: samples, noise: noise, seed: job.clip.id)
            prepared.append((job.clip, job.condition, EvalAudio.toPCM16(conditioned)))
        }

        let memBefore = MemoryProbe.snapshot()
        let downloadStart = CFAbsoluteTimeGetCurrent()
        let hadModel = AsrModels.modelsExist(at: modelDir, version: version)
        let models = try await AsrModels.downloadAndLoad(to: modelDir, version: version)
        let manager = AsrManager(config: .default, models: models)
        let loadSeconds = CFAbsoluteTimeGetCurrent() - downloadStart
        let memLoaded = MemoryProbe.snapshot()

        func run(_ pcm: [Int16]) async throws -> (ASRResult, Int, Int) {
            let floats = ParakeetLocalSTT.pcm16ToFloat(pcm)
            var state = try TdtDecoderState(decoderLayers: version.decoderLayers)
            let cpu0 = MemoryProbe.cpuMs()
            let began = CFAbsoluteTimeGetCurrent()
            let result = try await manager.transcribe(floats, decoderState: &state)
            let ms = Int(((CFAbsoluteTimeGetCurrent() - began) * 1000).rounded())
            return (result, ms, MemoryProbe.cpuMs() - cpu0)
        }
        if let first = prepared.first { _ = try await run(first.pcm) }  // first Neural Engine call compiles and caches
        var peakWired = memLoaded.wiredBytes
        for (idx, item) in prepared.enumerated() {
            let (plain, ms, cpu) = try await run(item.pcm)
            writer.write(EvalResult(
                engine: engine, config: "plain", clip: item.clip.id, condition: item.condition, hyp: plain.text,
                conf: Double(plain.confidence), minConf: plain.tokenTimings?.map { Double($0.confidence) }.min(),
                ms: ms, cpuMs: cpu, audioMs: item.pcm.count / 16, locale: nil, error: nil,
                wordTimes: Self.wordTimes(plain.tokenTimings)
            ))
            if version.isV3Family {
                let terms = ParakeetLocalSTT.buildCustomVocabulary(
                    wakeWord: "Benson", memorySnippet: nil, frontmostApp: nil, extraTerms: item.clip.screen ?? []
                )
                await manager.setCustomVocabulary(terms)
                let (biased, vms, vcpu) = try await run(item.pcm)
                await manager.setCustomVocabulary([])
                writer.write(EvalResult(
                    engine: engine, config: "screen", clip: item.clip.id, condition: item.condition, hyp: biased.text,
                    conf: Double(biased.confidence), minConf: biased.tokenTimings?.map { Double($0.confidence) }.min(),
                    ms: vms, cpuMs: vcpu, audioMs: item.pcm.count / 16, locale: nil, error: nil, wordTimes: nil
                ))
            }
            if idx % 25 == 0 { peakWired = max(peakWired, MemoryProbe.snapshot().wiredBytes) }
            if idx % 200 == 0 { print("stt-eval: \(engine) \(idx)/\(prepared.count)") }
        }
        let memAfter = MemoryProbe.snapshot()
        writer.writeSummary([
            "type": "summary", "engine": engine, "runs": prepared.count,
            "loadSeconds": loadSeconds, "downloadedNow": !hadModel,
            "downloadMB": Double(MemoryProbe.directoryBytes(modelDir)) / 1_048_576,
            "footprintBeforeMB": memBefore.footprintMB, "footprintLoadedMB": memLoaded.footprintMB,
            "footprintAfterMB": memAfter.footprintMB, "footprintPeakMB": memAfter.footprintPeakMB,
            "neuralLoadedMB": memLoaded.neuralMB, "neuralAfterMB": memAfter.neuralMB,
            "wiredBeforeMB": memBefore.wiredMB, "wiredLoadedMB": memLoaded.wiredMB,
            "wiredPeakMB": Double(max(peakWired, memAfter.wiredBytes)) / 1_048_576,
        ])
        await manager.cleanup()
    }

    /// Word start and end times from Parakeet's token timings (tokens starting with "▁" begin a word).
    static func wordTimes(_ tokens: [TokenTiming]?) -> [[Double]]? {
        guard let tokens, !tokens.isEmpty else { return nil }
        var out: [[Double]] = []
        for token in tokens {
            let startsWord = token.token.hasPrefix("▁") || token.token.hasPrefix(" ") || out.isEmpty
            if startsWord {
                out.append([token.startTime, token.endTime])
            } else if !out.isEmpty {
                out[out.count - 1][1] = token.endTime
            }
        }
        return out
    }

    // MARK: - Apple SpeechAnalyzer

    private func runApple(engine: String, jobs: [(clip: EvalClip, condition: String)], dir: URL, noise: [Float]?, writer: JSONLWriter) async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("SpeechAnalyzer needs macOS 26") }
        let dictation = engine == "apple-dictation"
        let localeMode = env["BENSON_EVAL_LOCALE"] ?? "matched"
        let useContext = env["BENSON_EVAL_CONTEXT"] == "1"
        let realtime = env["BENSON_EVAL_REALTIME"] == "1"
        let config = "\(localeMode)\(useContext ? "+context" : "")\(realtime ? "+realtime" : "")"

        // Resolve every clip's locale first so the work can run one locale at a time
        // (an app may reserve only a few locales' assets at once).
        var resolved: [String: Locale] = [:]
        var byLocale: [String: [(clip: EvalClip, condition: String)]] = [:]
        var unsupported = 0
        for job in jobs {
            let wanted = localeMode == "matched" ? job.clip.region : localeMode
            if localeMode != "matched", job.clip.lang != String(localeMode.prefix(2)) { continue }
            let key = wanted
            if resolved[key] == nil {
                let target = Locale(identifier: wanted)
                var match = dictation
                    ? await DictationTranscriber.supportedLocale(equivalentTo: target)
                    : await SpeechTranscriber.supportedLocale(equivalentTo: target)
                if match == nil, job.clip.lang == "en" {
                    match = dictation
                        ? await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
                        : await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
                }
                if let match { resolved[key] = match }
            }
            guard let match = resolved[key] else { unsupported += 1; continue }
            byLocale[match.identifier(.bcp47), default: []].append(job)
        }
        let mapping = resolved.map { "\($0.key)->\($0.value.identifier(.bcp47))" }.sorted()
        print("stt-eval: \(engine) locales \(mapping), unsupported runs \(unsupported)")

        let memBefore = MemoryProbe.snapshot()
        var peakWired = memBefore.wiredBytes
        var installs: [String: Any] = [:]
        var setupMs: [Int] = []
        var done = 0
        for (localeID, group) in byLocale.sorted(by: { $0.key < $1.key }) {
            let locale = Locale(identifier: localeID)
            // Asset download, timed and sized once per locale.
            let probeModule: any SpeechModule = dictation
                ? DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
                : SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
            var reservedHere = false
            do {
                // An app may reserve only a few locales (5): free the test's earlier reservations first.
                for old in await AssetInventory.reservedLocales {
                    await AssetInventory.release(reservedLocale: old)
                }
                let status = await AssetInventory.status(forModules: [probeModule])
                if status != .installed {
                    reservedHere = (try? await AssetInventory.reserve(locale: locale)) ?? false
                }
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [probeModule]) {
                    let began = CFAbsoluteTimeGetCurrent()
                    try await request.downloadAndInstall()
                    installs[localeID] = [
                        "seconds": CFAbsoluteTimeGetCurrent() - began,
                        "progressTotalUnits": request.progress.totalUnitCount,
                    ]
                } else {
                    installs[localeID] = ["alreadyInstalled": true]
                }
            } catch {
                installs[localeID] = ["error": error.localizedDescription]
                for job in group {
                    writer.write(EvalResult(engine: engine, config: config, clip: job.clip.id, condition: job.condition, hyp: "",
                                            conf: nil, minConf: nil, ms: 0, cpuMs: 0, audioMs: 0, locale: localeID,
                                            error: "asset install failed: \(error.localizedDescription)", wordTimes: nil))
                }
                continue
            }

            for job in group {
                guard let samples = EvalAudio.loadSamples(dir.appendingPathComponent(job.clip.path)) else { continue }
                let conditioned = EvalAudio.apply(job.condition, to: samples, noise: noise, seed: job.clip.id)
                let pcm = EvalAudio.toPCM16(conditioned)
                let context = useContext ? Array(Set((job.clip.screen ?? []) + ["Benson"])).sorted() : []
                do {
                    let out = try await AppleRecognizer.transcribe(
                        pcm: pcm, locale: locale, dictation: dictation, contextualStrings: context, realtime: realtime
                    )
                    setupMs.append(out.setupMs)
                    writer.write(EvalResult(
                        engine: engine, config: config, clip: job.clip.id, condition: job.condition, hyp: out.text,
                        conf: out.meanConfidence, minConf: out.minConfidence, ms: out.ms, cpuMs: out.cpuMs,
                        audioMs: pcm.count / 16, locale: localeID, error: nil, wordTimes: nil
                    ))
                } catch {
                    writer.write(EvalResult(engine: engine, config: config, clip: job.clip.id, condition: job.condition, hyp: "",
                                            conf: nil, minConf: nil, ms: 0, cpuMs: 0, audioMs: pcm.count / 16, locale: localeID,
                                            error: error.localizedDescription, wordTimes: nil))
                }
                done += 1
                if done % 25 == 0 { peakWired = max(peakWired, MemoryProbe.snapshot().wiredBytes) }
                if done % 200 == 0 { print("stt-eval: \(engine) \(done)/\(jobs.count)") }
            }
            if reservedHere {
                await AssetInventory.release(reservedLocale: locale)
            }
        }
        let memAfter = MemoryProbe.snapshot()
        writer.writeSummary([
            "type": "summary", "engine": engine, "config": config, "runs": done, "locales": mapping,
            "installs": installs, "setupMsMedian": setupMs.sorted().dropFirst(setupMs.count / 2).first ?? 0,
            "footprintBeforeMB": memBefore.footprintMB, "footprintAfterMB": memAfter.footprintMB,
            "footprintPeakMB": memAfter.footprintPeakMB, "neuralAfterMB": memAfter.neuralMB,
            "wiredBeforeMB": memBefore.wiredMB, "wiredPeakMB": Double(max(peakWired, memAfter.wiredBytes)) / 1_048_576,
        ])
    }
}

// MARK: - Apple recognizer driver

@available(macOS 26.0, *)
enum AppleRecognizer {
    struct Output {
        var text: String
        var meanConfidence: Double?
        var minConfidence: Double?
        /// Time to final text: the whole clip at full speed, or (real time) from the last audio to the final result.
        var ms: Int
        var setupMs: Int
        var cpuMs: Int
    }

    /// The options mirror ModernSpeechEngine (no `.fastResults`, contextual strings under `.general`),
    /// plus `.transcriptionConfidence` so a low-confidence re-check can be simulated.
    static func transcribe(pcm: [Int16], locale: Locale, dictation: Bool, contextualStrings: [String], realtime: Bool) async throws -> Output {
        let setupStart = CFAbsoluteTimeGetCurrent()
        let module: any SpeechModule
        let results: AsyncThrowingStream<(String, [Double], Bool), Error>
        if dictation {
            let m = DictationTranscriber(
                locale: locale, contentHints: [.shortForm], transcriptionOptions: [],
                reportingOptions: realtime ? [.volatileResults] : [], attributeOptions: [.transcriptionConfidence]
            )
            module = m
            results = AsyncThrowingStream { cont in
                let task = Task {
                    do {
                        for try await r in m.results {
                            cont.yield((String(r.text.characters), r.text.runs.compactMap { $0.transcriptionConfidence }, r.isFinal))
                        }
                        cont.finish()
                    } catch { cont.finish(throwing: error) }
                }
                cont.onTermination = { _ in task.cancel() }
            }
        } else {
            let m = SpeechTranscriber(
                locale: locale, transcriptionOptions: [],
                reportingOptions: realtime ? [.volatileResults] : [], attributeOptions: [.transcriptionConfidence]
            )
            module = m
            results = AsyncThrowingStream { cont in
                let task = Task {
                    do {
                        for try await r in m.results {
                            cont.yield((String(r.text.characters), r.text.runs.compactMap { $0.transcriptionConfidence }, r.isFinal))
                        }
                        cont.finish()
                    } catch { cont.finish(throwing: error) }
                }
                cont.onTermination = { _ in task.cancel() }
            }
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw NSError(domain: "stt-eval", code: 1, userInfo: [NSLocalizedDescriptionKey: "no audio format"])
        }
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        if !contextualStrings.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = contextualStrings
            try await analyzer.setContext(ctx)
        }
        try await analyzer.prepareToAnalyze(in: format)
        let setupMs = Int(((CFAbsoluteTimeGetCurrent() - setupStart) * 1000).rounded())

        let buffer = try EvalAudio.buffer(pcm: pcm, format: format)
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        let collector = Task { () throws -> (String, [Double], CFAbsoluteTime) in
            var finals: [String] = []
            var confs: [Double] = []
            var lastFinalAt = CFAbsoluteTimeGetCurrent()
            for try await (text, c, isFinal) in results where isFinal {
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { finals.append(t) }
                confs += c
                lastFinalAt = CFAbsoluteTimeGetCurrent()
            }
            return (finals.joined(separator: " "), confs, lastFinalAt)
        }
        let cpu0 = MemoryProbe.cpuMs()
        let began = CFAbsoluteTimeGetCurrent()
        try await analyzer.start(inputSequence: stream)
        var endOfAudio = began
        if realtime {
            // 100 ms chunks at the speed a microphone delivers them.
            let chunk = Int(format.sampleRate / 10)
            var offset = 0
            while offset < Int(buffer.frameLength) {
                let n = min(chunk, Int(buffer.frameLength) - offset)
                input.yield(AnalyzerInput(buffer: try EvalAudio.slice(buffer, from: offset, count: n)))
                offset += n
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            endOfAudio = CFAbsoluteTimeGetCurrent()
        } else {
            input.yield(AnalyzerInput(buffer: buffer))
        }
        input.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let (text, confs, lastFinalAt) = try await collector.value
        let ms = Int(((max(lastFinalAt, endOfAudio) - (realtime ? endOfAudio : began)) * 1000).rounded())
        return Output(
            text: text,
            meanConfidence: confs.isEmpty ? nil : confs.reduce(0, +) / Double(confs.count),
            minConfidence: confs.min(),
            ms: ms, setupMs: setupMs, cpuMs: MemoryProbe.cpuMs() - cpu0
        )
    }
}

// MARK: - Manifest, audio conditions, measurement helpers

struct EvalManifest: Decodable {
    let clips: [EvalClip]
    let noise: [String: String]?
}

struct EvalClip: Decodable, Sendable {
    let id: String
    let path: String
    let ref: String
    let lang: String
    let locale: String
    let region: String
    let source: String
    let group: String
    let speaker: String?
    let core: Bool?
    let names: [String]?
    let screen: [String]?
    let kind: String?
    /// The recording at the device rate (VCTK's 48 kHz originals, your own recordings), when there is one.
    let native: String?
    let nativeRate: Int?
}

struct EvalResult: Encodable {
    let engine: String
    let config: String
    let clip: String
    let condition: String
    let hyp: String
    let conf: Double?
    let minConf: Double?
    let ms: Int
    let cpuMs: Int
    let audioMs: Int
    let locale: String?
    let error: String?
    let wordTimes: [[Double]]?
}

final class JSONLWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let encoder = JSONEncoder()

    init(path: String) throws {
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    func writeRaw(_ data: Data) {
        guard !data.isEmpty else { return }
        handle.write(data)
    }

    func write<T: Encodable>(_ value: T) {
        guard var data = try? encoder.encode(value) else { return }
        data.append(0x0A)
        handle.write(data)
    }

    func writeSummary(_ dict: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        handle.write(data)
    }

    func close() {
        try? handle.close()
    }
}

final class OnceFlag: @unchecked Sendable {
    var done = false
}

enum EvalAudio {
    static func loadSamples(_ url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url), let pcm = VoiceRegressionHarness.pcm16Samples(fromWAV: data) else { return nil }
        return pcm.map { Float($0) / 32_768 }
    }

    static func toPCM16(_ samples: [Float]) -> [Int16] {
        samples.map { Int16(max(-32_768, min(32_767, ($0 * 32_768).rounded()))) }
    }

    static func buffer(pcm: [Int16], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let src = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(max(1, pcm.count)))!
        src.frameLength = AVAudioFrameCount(pcm.count)
        pcm.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { src.int16ChannelData![0].update(from: base, count: pcm.count) }
        }
        if format == source { return src }
        guard let converter = AVAudioConverter(from: source, to: format) else {
            throw NSError(domain: "stt-eval", code: 2, userInfo: [NSLocalizedDescriptionKey: "no converter to \(format)"])
        }
        let capacity = AVAudioFrameCount(Double(pcm.count) * format.sampleRate / 16_000) + 1_024
        let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)!
        let given = OnceFlag()
        var error: NSError?
        _ = converter.convert(to: out, error: &error) { _, status in
            if given.done { status.pointee = .endOfStream; return nil }
            given.done = true
            status.pointee = .haveData
            return src
        }
        if let error { throw error }
        return out
    }

    static func slice(_ buffer: AVAudioPCMBuffer, from offset: Int, count: Int) throws -> AVAudioPCMBuffer {
        let out = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(count))!
        out.frameLength = AVAudioFrameCount(count)
        let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        let src = buffer.audioBufferList.pointee.mBuffers
        let dst = out.mutableAudioBufferList.pointee.mBuffers
        guard let s = src.mData, let d = dst.mData else { throw NSError(domain: "stt-eval", code: 3) }
        memcpy(d, s.advanced(by: offset * bytesPerFrame), count * bytesPerFrame)
        return out
    }

    /// clean, cafe<SNR dB> (DEMAND cafeteria noise at that signal-to-noise ratio) or bt (Bluetooth
    /// headset mic: 300-3400 Hz, 8 kHz, 8-bit mu-law, back to 16 kHz).
    static func apply(_ condition: String, to samples: [Float], noise: [Float]?, seed: String) -> [Float] {
        if condition.hasPrefix("cafe"), let noise, let snr = Double(condition.dropFirst(4)) {
            return mix(samples, noise: noise, snrDb: snr, seed: seed)
        }
        if condition == "bt" {
            return narrowband(samples)
        }
        return samples
    }

    /// Active speech level: mean power of the 20 ms frames within 30 dB of the loudest frame.
    static func activePower(_ x: [Float]) -> Double {
        let frame = 320
        var powers: [Double] = []
        var i = 0
        while i + frame <= x.count {
            var s = 0.0
            for j in i..<(i + frame) { s += Double(x[j]) * Double(x[j]) }
            powers.append(s / Double(frame))
            i += frame
        }
        guard let peak = powers.max(), peak > 0 else { return 0 }
        let active = powers.filter { $0 >= peak / 1_000 }
        return active.reduce(0, +) / Double(max(1, active.count))
    }

    static func mix(_ speech: [Float], noise: [Float], snrDb: Double, seed: String) -> [Float] {
        guard !noise.isEmpty else { return speech }
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in seed.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        let start = Int(hash % UInt64(max(1, noise.count - speech.count)))
        var segment = [Float](repeating: 0, count: speech.count)
        for i in 0..<speech.count { segment[i] = noise[(start + i) % noise.count] }
        let ps = activePower(speech)
        var pn = 0.0
        for v in segment { pn += Double(v) * Double(v) }
        pn /= Double(max(1, segment.count))
        guard ps > 0, pn > 0 else { return speech }
        let gain = Float((ps / (pn * pow(10, snrDb / 10))).squareRoot())
        var out = [Float](repeating: 0, count: speech.count)
        var peak: Float = 0
        for i in 0..<speech.count {
            out[i] = speech[i] + gain * segment[i]
            peak = max(peak, abs(out[i]))
        }
        if peak > 0.99 {
            let scale = 0.99 / peak
            for i in 0..<out.count { out[i] *= scale }
        }
        return out
    }

    struct Biquad {
        var b0, b1, b2, a1, a2: Double
        var z1 = 0.0, z2 = 0.0

        static func lowPass(_ f: Double, _ fs: Double, q: Double = 0.7071) -> Biquad {
            let w = 2 * Double.pi * f / fs, alpha = sin(w) / (2 * q), c = cos(w), a0 = 1 + alpha
            return Biquad(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0, b2: (1 - c) / 2 / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0)
        }

        static func highPass(_ f: Double, _ fs: Double, q: Double = 0.7071) -> Biquad {
            let w = 2 * Double.pi * f / fs, alpha = sin(w) / (2 * q), c = cos(w), a0 = 1 + alpha
            return Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0)
        }

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    static func filter(_ x: [Float], _ stages: [Biquad]) -> [Float] {
        var stages = stages
        return x.map { v in
            var y = Double(v)
            for i in stages.indices { y = stages[i].process(y) }
            return Float(y)
        }
    }

    static func narrowband(_ x: [Float]) -> [Float] {
        let fs = 16_000.0
        let band = filter(x, [.highPass(300, fs), .highPass(300, fs), .lowPass(3_400, fs), .lowPass(3_400, fs), .lowPass(3_400, fs)])
        // 8 kHz, 8-bit mu-law (G.711-like) quantisation.
        var narrow: [Float] = []
        narrow.reserveCapacity(band.count / 2)
        let mu: Float = 255
        for i in stride(from: 0, to: band.count, by: 2) {
            let v = max(-1, min(1, band[i]))
            let encoded = (v < 0 ? -1 : 1) * log(1 + mu * abs(v)) / log(1 + mu)
            let q = (encoded * 127).rounded() / 127
            narrow.append((q < 0 ? -1 : 1) * (pow(1 + mu, abs(q)) - 1) / mu)
        }
        // Back to 16 kHz: zero-stuff and low-pass (gain 2 to keep the level).
        var up = [Float](repeating: 0, count: narrow.count * 2)
        for (i, v) in narrow.enumerated() { up[2 * i] = 2 * v }
        return filter(up, [.lowPass(3_600, fs), .lowPass(3_600, fs), .lowPass(3_600, fs)])
    }
}

enum MemoryProbe {
    struct Snapshot {
        var footprintBytes: UInt64
        var footprintPeakBytes: UInt64
        var neuralBytes: UInt64
        var wiredBytes: UInt64

        var footprintMB: Double { Double(footprintBytes) / 1_048_576 }
        var footprintPeakMB: Double { Double(footprintPeakBytes) / 1_048_576 }
        var neuralMB: Double { Double(neuralBytes) / 1_048_576 }
        var wiredMB: Double { Double(wiredBytes) / 1_048_576 }
    }

    static func snapshot() -> Snapshot {
        let mem = ProcessMemorySnapshot.current()
        return Snapshot(
            footprintBytes: mem?.footprintBytes ?? 0,
            footprintPeakBytes: mem?.footprintPeakBytes ?? 0,
            neuralBytes: mem?.neuralBytes ?? 0,
            wiredBytes: systemWiredBytes()
        )
    }

    /// System-wide wired memory (the Neural Engine and GPU buffers of loaded models are wired).
    static func systemWiredBytes() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kerr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return UInt64(stats.wire_count) * UInt64(sysconf(_SC_PAGESIZE))
    }

    /// CPU time (user + system) this process has used, in milliseconds.
    static func cpuMs() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) * 1000 + Double(usage.ru_utime.tv_usec) / 1000
        let sys = Double(usage.ru_stime.tv_sec) * 1000 + Double(usage.ru_stime.tv_usec) / 1000
        return Int((user + sys).rounded())
    }

    static func directoryBytes(_ url: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: UInt64 = 0
        for case let file as URL in enumerator {
            total += UInt64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}
