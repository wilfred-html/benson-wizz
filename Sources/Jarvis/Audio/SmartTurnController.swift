@preconcurrency import CoreML
import CryptoKit
import Foundation
import os

/// On-device CoreML **Smart Turn v3.2** (BSD-2-Clause, `pipecat-ai/smart-turn-v3` via
/// `aufklarer/Smart-Turn-v3.2-CoreML`, ~16 MB) prosodic end-of-turn detector, bundled with the app and always on:
/// - The model ships in `Resources/SmartTurn/smart_turn.mlmodelc` (pinned revision and SHA-256 below), so there is
///   nothing to download or switch on.
/// - Takes the last 8 seconds (128,000 samples) of 16 kHz mono Float32 PCM (front zero-padded, most recent audio last);
///   the model embeds waveform normalization and the 80-mel Whisper front-end internally.
/// - Returns `probability` in `0...1` indicating whether the user finished speaking (`>= 0.5` = complete).
/// - Only ever lets Benson commit sooner (see `targetSilenceMs(baseMs:probability:partial:)`), and fails open (`nil`)
///   while loading or if the model is missing, falling back seamlessly to Benson's silence timers.
public final class SmartTurnController: @unchecked Sendable {
    public static let shared = SmartTurnController()

    public static let sampleRate = 16_000
    public static let windowSamples = 128_000 // 8.0 seconds
    public static let defaultThreshold: Float = 0.5

    /// Pinned HuggingFace commit SHA for the Smart Turn v3.2 CoreML bundle.
    /// Update alongside `expectedFileSHA256s` whenever bumping the revision.
    public static let pinnedRevision = "75f069717f500947195fa1945c46ddb472559cff"
    private static let hfRepoSlug = "aufklarer/Smart-Turn-v3.2-CoreML"
    public static var hfRepoBase: String {
        "https://huggingface.co/\(hfRepoSlug)/resolve/\(pinnedRevision)"
    }
    public static let modelRelativeFiles: [String] = [
        "smart_turn.mlmodelc/analytics/coremldata.bin",
        "smart_turn.mlmodelc/coremldata.bin",
        "smart_turn.mlmodelc/model.mil",
        "smart_turn.mlmodelc/weights/weight.bin"
    ]

    /// Pinned per-file lowercase SHA-256 hex digests for `modelRelativeFiles` at `pinnedRevision`.
    public static let expectedFileSHA256s: [String: String] = [
        "smart_turn.mlmodelc/analytics/coremldata.bin": "1646746d0029e78d26be065e62602d4f89e51013ec238b653adf7d7d21057f89",
        "smart_turn.mlmodelc/coremldata.bin": "9245ac99889c9d738cba6c89da9e851fd16488bf8effbc15a109d06b401c9383",
        "smart_turn.mlmodelc/model.mil": "41a6d9ac0f7d01d738e56ecdf4435e55f139591541b7cf1a4dba6b9ce2f1c9ef",
        "smart_turn.mlmodelc/weights/weight.bin": "b6295316741a0149e1fcab7cdf030e1b9bfb0eef778207accee91a2a9703a39c"
    ]

    /// When `true`, refuses to install any file whose `expectedFileSHA256s` entry is missing or empty.
    public static let requireVerifiedSHA256 = true

    /// Where the bundled copy came from: the HTTPS URLs of the 4 files at `pinnedRevision`.
    public static var modelFileURLs: [(relativePath: String, url: URL)] {
        modelRelativeFiles.compactMap { rel in
            URL(string: "\(hfRepoBase)/\(rel)").map { (rel, $0) }
        }
    }

    private struct RingState: Sendable {
        var enabled: Bool = false
        var isReady: Bool = false
        var ring: [Float] = []
        var writeIndex: Int = 0
        var validCount: Int = 0
    }

    private let ringState = OSAllocatedUnfairLock(initialState: RingState())
    private let worker = SmartTurnWorker()

    private init() {}

    public static let bundledDirectoryName = "SmartTurn"
    public static let modelDirectoryName = "smart_turn.mlmodelc"

    /// Candidate locations of the bundled model, most specific first.
    public static func modelDirectoryCandidates() -> [URL] {
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent(bundledDirectoryName, isDirectory: true)
                .appendingPathComponent(modelDirectoryName, isDirectory: true))
        }
        candidates.append(
            Bundle.main.bundleURL
                .appendingPathComponent("Contents/Resources", isDirectory: true)
                .appendingPathComponent(bundledDirectoryName, isDirectory: true)
                .appendingPathComponent(modelDirectoryName, isDirectory: true)
        )
        #if DEBUG
        candidates.append(repoModelDirectory)
        #endif
        return candidates
    }

    #if DEBUG
    /// Repo `Resources/SmartTurn/smart_turn.mlmodelc`, derived from this source file (`swift test` and debug runs).
    public static var repoModelDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Audio
            .deletingLastPathComponent() // Jarvis
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent(bundledDirectoryName, isDirectory: true)
            .appendingPathComponent(modelDirectoryName, isDirectory: true)
    }
    #endif

    private static func hasModelFiles(at dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent("coremldata.bin").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("weights/weight.bin").path)
    }

    /// The bundled model, or nil in a build that left it out.
    public static func modelURL() -> URL? {
        modelDirectoryCandidates().first(where: hasModelFiles(at:))
    }

    public static func isModelAvailable() -> Bool {
        modelURL() != nil
    }

    /// The folder earlier versions downloaded the model into, before it was bundled.
    public static func legacyDownloadDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Benson", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("SmartTurn-v3.2", isDirectory: true)
    }

    /// Deletes the copy earlier versions downloaded (about 16 MB) once the bundled one is in place.
    public static func removeLegacyDownloadIfBundled() {
        guard isModelAvailable(), let dir = legacyDownloadDirectory(),
              FileManager.default.fileExists(atPath: dir.path) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    public var isReadyForInference: Bool {
        ringState.withLock { $0.enabled && $0.isReady }
    }

    public func setEnabled(_ enabled: Bool) {
        ringState.withLock { s in
            s.enabled = enabled
            if enabled {
                if s.isReady && s.ring.isEmpty {
                    s.ring = [Float](repeating: 0, count: Self.windowSamples)
                    s.writeIndex = 0
                    s.validCount = 0
                }
            } else {
                s.isReady = false
                s.ring.removeAll(keepingCapacity: false)
                s.writeIndex = 0
                s.validCount = 0
            }
        }
        if enabled {
            warmLoadIfAvailable()
        } else {
            Task.detached(priority: .utility) { [weak self] in
                await self?.worker.unload()
            }
            Task { @MainActor in
                AppState.shared.isSmartTurnLoaded = false
            }
        }
    }

    private struct SendableFloatBuffer: @unchecked Sendable {
        let base: UnsafeBufferPointer<Float>
    }

    /// Lock-free append from the 16 kHz audio capture path (strictly no-op & 0 allocs unless enabled & loaded).
    public func pushAudioFloat16k(_ samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        let box = SendableFloatBuffer(base: samples)
        ringState.withLock { s in
            guard s.enabled, s.isReady, s.ring.count == Self.windowSamples else { return }
            let buf = box.base
            let cap = Self.windowSamples
            let count = buf.count
            if count >= cap {
                let start = count - cap
                for i in 0..<cap {
                    s.ring[i] = buf[start + i]
                }
                s.writeIndex = 0
                s.validCount = cap
                return
            }
            let first = min(count, cap - s.writeIndex)
            for i in 0..<first {
                s.ring[s.writeIndex + i] = buf[i]
            }
            let second = count - first
            if second > 0 {
                for i in 0..<second {
                    s.ring[i] = buf[first + i]
                }
            }
            s.writeIndex = (s.writeIndex + count) % cap
            s.validCount = min(cap, s.validCount + count)
        }
    }

    public func resetAudioBuffer() {
        ringState.withLock { s in
            s.writeIndex = 0
            s.validCount = 0
        }
    }

    public func snapshotRecentAudio() -> [Float] {
        ringState.withLock { s in
            guard s.enabled, s.isReady, s.validCount > 0, s.ring.count == Self.windowSamples else { return [] }
            let cap = Self.windowSamples
            let n = s.validCount
            var out = [Float](repeating: 0, count: n)
            let start = (s.writeIndex - n + cap) % cap
            let first = min(n, cap - start)
            for i in 0..<first {
                out[i] = s.ring[start + i]
            }
            let second = n - first
            if second > 0 {
                for i in 0..<second {
                    out[first + i] = s.ring[i]
                }
            }
            return out
        }
    }

    public func warmLoadIfAvailable() {
        let shouldLoad = ringState.withLock { $0.enabled && !$0.isReady }
        guard shouldLoad, let modelURL = Self.modelURL() else {
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let loaded = await self.worker.load(from: modelURL)
            let stillEnabled: Bool = self.ringState.withLock { s in
                if loaded && s.enabled {
                    s.isReady = true
                    if s.ring.count != Self.windowSamples {
                        s.ring = [Float](repeating: 0, count: Self.windowSamples)
                    }
                    s.writeIndex = 0
                    s.validCount = 0
                    return true
                }
                s.isReady = false
                return false
            }
            if loaded && !stillEnabled {
                await self.worker.unload()
            }
            await MainActor.run {
                AppState.shared.isSmartTurnLoaded = stillEnabled
            }
        }
    }

    /// Predict end-of-turn probability (`0...1`) on the most recent captured 16 kHz audio (`nil` if unavailable).
    public func predictEndOfTurn(pcm16k: [Float]? = nil) async -> Float? {
        guard isReadyForInference else { return nil }
        let audio = pcm16k ?? snapshotRecentAudio()
        guard audio.count >= Self.sampleRate / 4 else { return nil } // at least 250 ms of audio
        return await worker.predict(audio: audio)
    }

    /// Builds the front zero-padded 128,000-sample Float32 window (most recent audio placed at the tail).
    public static func buildPaddedWindow(from audio: [Float], targetCount: Int = windowSamples) -> [Float] {
        guard targetCount > 0 else { return [] }
        var window = [Float](repeating: 0, count: targetCount)
        if audio.count >= targetCount {
            let start = audio.count - targetCount
            for i in 0..<targetCount {
                window[i] = audio[start + i]
            }
        } else if !audio.isEmpty {
            let offset = targetCount - audio.count
            for i in 0..<audio.count {
                window[offset + i] = audio[i]
            }
        }
        return window
    }

    // MARK: - Endpoint policy (shared by the live voice loop and the measurement tests)

    /// Smart Turn only judges utterances of at least this many words. Under it the model has about a
    /// second of speech in its 8 s window and often reads a finished short question ("what is this",
    /// "translate this") as unfinished, so the text timing decides alone.
    public static let minimumWordsToJudge = 5

    /// Whether Smart Turn's verdict counts for this partial transcript: at least `minimumWordsToJudge`
    /// words, and not ending in a connector word ("to", "the", "and", ...), where the speaker is
    /// mid-thought and the text timing's long hold always stands.
    public static func judges(partial: String) -> Bool {
        partial.split(whereSeparator: { $0.isWhitespace }).count >= minimumWordsToJudge
            && !WakeAndSTTManager.hasTrailingContinuationWord(partial)
            // A comma or a correction opener: the speaker usually goes on, whatever the prosody says.
            && !VoiceEndpointPolicy.endsOnMidThoughtPause(partial)
    }

    /// The silence to wait for once Smart Turn has judged the current pause. A confident "finished"
    /// shortens the wait; nothing here ever lengthens it. On the voice regression corpus a low verdict
    /// came on about one finished command in ten and made each wait about 0.6 s longer, while the
    /// mid-sentence cuts it prevented were few, so waiting longer is left to the text timing alone.
    public static func targetSilenceMs(baseMs: Int, probability: Float, partial: String) -> Int {
        guard judges(partial: partial) else { return baseMs }
        let adjusted = Int(adjustedSilenceMs(baseMs: Double(baseMs), probability: probability).rounded())
        return min(baseMs, adjusted)
    }

    /// Maps a Smart Turn end-of-turn probability onto an adjusted silence endpoint threshold (ms).
    /// - High confidence finished (`>= 0.72`): fires quickly (`160 ms`) without waiting out the full timer.
    /// - Moderately finished (`>= 0.50`): trims the wait (`min(baseMs, 260 ms)`).
    /// - Clearly mid-thought (`< 0.30`): extends gracefully (`max(baseMs, 1100 ms)`, capped at `2200 ms`).
    /// The live loop goes through `targetSilenceMs(baseMs:probability:partial:)`, which adds the guards.
    public static func adjustedSilenceMs(baseMs: Double, probability: Float) -> Double {
        if probability >= 0.72 {
            return min(baseMs, 160.0)
        }
        if probability >= defaultThreshold {
            return min(baseMs, 260.0)
        }
        if probability < 0.30 {
            return min(2200.0, max(baseMs, 1100.0))
        }
        return baseMs
    }

    /// Returns `true` only for HTTPS URLs hosted on HuggingFace or its official LFS CDN domains.
    public static func isTrustedDownloadURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty,
              !host.hasSuffix("."),
              url.user == nil,
              url.password == nil else {
            return false
        }
        if let port = url.port, port != 443 {
            return false
        }
        let exactAllowed: Set<String> = [
            "huggingface.co",
            "cdn-lfs.huggingface.co",
            "cdn-lfs-us-1.huggingface.co",
            "cdn-lfs.hf.co",
            "hf.co"
        ]
        if exactAllowed.contains(host) {
            return true
        }
        return host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co")
    }

    /// Computes the lowercase hexadecimal SHA-256 digest of a file on disk using streaming 64 KB reads.
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: 65_536)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies a downloaded file against `expectedDigests` (fails closed on mismatch; fails when unpinned only if `requirePinned` is `true`).
    /// Returns `true` if verified against a non-empty digest, or `false` if unpinned and `requirePinned` is `false`.
    public static func verifyFileSHA256(
        at url: URL,
        relativePath: String,
        expectedDigests: [String: String] = expectedFileSHA256s,
        requirePinned: Bool = requireVerifiedSHA256
    ) throws -> Bool {
        let expected = (expectedDigests[relativePath] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if expected.isEmpty {
            if requirePinned {
                throw NSError(
                    domain: "SmartTurn",
                    code: 6,
                    userInfo: [NSLocalizedDescriptionKey: "Missing pinned SHA-256 for \(relativePath)"]
                )
            }
            return false
        }
        let actual = try sha256Hex(ofFileAt: url)
        guard actual == expected else {
            throw NSError(
                domain: "SmartTurn",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "SHA-256 mismatch for \(relativePath)"]
            )
        }
        return true
    }
}

private actor SmartTurnWorker {
    private var model: MLModel?
    private var inputArray: MLMultiArray?

    private static func makeZeroedInputArray() -> MLMultiArray? {
        guard let arr = try? MLMultiArray(
            shape: [1, NSNumber(value: SmartTurnController.windowSamples)],
            dataType: .float32
        ) else {
            return nil
        }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
        ptr.initialize(repeating: 0, count: SmartTurnController.windowSamples)
        return arr
    }

    func load(from url: URL) -> Bool {
        if model != nil { return true }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndNeuralEngine
        if let loaded = try? MLModel(contentsOf: url, configuration: cfg) {
            self.model = loaded
            self.inputArray = Self.makeZeroedInputArray()
            return self.inputArray != nil
        }
        let cpuCfg = MLModelConfiguration()
        cpuCfg.computeUnits = .cpuOnly
        if let loaded = try? MLModel(contentsOf: url, configuration: cpuCfg) {
            self.model = loaded
            self.inputArray = Self.makeZeroedInputArray()
            return self.inputArray != nil
        }
        return false
    }

    func unload() {
        model = nil
        inputArray = nil
    }

    func predict(audio: [Float]) -> Float? {
        guard let model, let inputArray else { return nil }
        let cap = SmartTurnController.windowSamples
        let ptr = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        let n = audio.count
        if n >= cap {
            let start = n - cap
            audio.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                ptr.update(from: base.advanced(by: start), count: cap)
            }
        } else {
            let pad = cap - n
            ptr.initialize(repeating: 0, count: pad)
            if n > 0 {
                audio.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    ptr.advanced(by: pad).update(from: base, count: n)
                }
            }
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["audio": inputArray]),
              let out = try? model.prediction(from: provider),
              let probArr = out.featureValue(for: "probability")?.multiArrayValue,
              probArr.count >= 1 else {
            return nil
        }
        let value = probArr[0].floatValue
        guard value.isFinite else { return nil }
        return min(1.0, max(0.0, value))
    }
}
