import Foundation

/// How speech becomes text. There is no setting: Benson picks the mode (see `AppState.sttMode`) and the language
/// plan (`SpeechLanguagePlan`).
/// - `appleLocal`: Apple's on-device speech recognition hears the wake phrase (only when Earlybird is missing), $0
/// - `earlybird`: Bundled native Swift + Accelerate `Earlybird-29M` hears the wake phrase; the Parakeet voice pack (or Apple's
///   speech recognition, for a language Parakeet does not cover) transcribes commands, $0
/// - `parakeet`: Earlybird streaming trigger with every command refined by Parakeet, $0
public enum STTProviderMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleLocal = "apple"
    case earlybird = "earlybird"
    case parakeet = "parakeet"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .appleLocal: return "Apple"
        case .earlybird: return "Earlybird"
        case .parakeet: return "Parakeet"
        }
    }

    /// True for modes that can use bundled Earlybird-29M as the live streaming wake/partial trigger
    /// (avoiding Apple Speech Recognition permission prompts when Earlybird weights are on disk).
    public var usesEarlybirdTriggerWhenAvailable: Bool {
        self != .appleLocal
    }
}

/// Tri-state outcome for post-VAD STT refinement so callers distinguish genuine silence from an engine that
/// could not run (not installed, no permission, timed out).
public enum TranscriptionOutcome: Sendable, Equatable {
    case text(String, latencyMs: Int)
    case emptySilence(latencyMs: Int)
    case unavailable
}

/// Helpers shared by the on-device speech engines (Earlybird, Parakeet and Apple's speech recognition).
public enum TranscriptHelpers {
    /// Percentile-based Automatic Gain Normalization with soft clipping for quiet/relaxed voice clips
    /// (targets ~-18 dBFS RMS, max +21.6 dB boost, ignores single-sample clicks/pops, never amplifies silence).
    public static func normalizePCM16kForSTT(_ samples: [Int16]) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        let scale: Float = 1.0 / 32768.0
        let bins = 1024
        var histogram = [Int](repeating: 0, count: bins)
        var activeSqSum: Double = 0
        var activeCount = 0
        var maxAbs: Float = 0
        for s in samples {
            let v = max(-1.0, min(1.0, Float(s) * scale))
            let a = abs(v)
            if a > maxAbs { maxAbs = a }
            if a > 0.0015 {
                activeSqSum += Double(v) * Double(v)
                activeCount += 1
                let b = min(bins - 1, Int(a * Float(bins)))
                histogram[b] += 1
            }
        }
        guard activeCount > 0 && maxAbs > 0.0015 else { return samples }
        let activeRMS = Float(sqrt(activeSqSum / Double(activeCount)))
        let gain = ParakeetLocalSTT.computeRobustGain(
            activeRMS: activeRMS,
            histogram: histogram,
            activeCount: activeCount
        )
        guard gain > 1.02 else { return samples }
        return samples.map { s in
            let shaped = ParakeetLocalSTT.softClip(Float(s) * scale * gain)
            let boosted = max(-32768.0, min(32767.0, (shaped * 32768.0).rounded()))
            return Int16(boosted)
        }
    }

    /// Wrap 16 kHz mono Int16 PCM samples into a compact RIFF/WAVE buffer (~32 KB/s).
    public static func wrapPCM16kMonoInWAV(_ samples: [Int16]) -> Data {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let pcmByteCount = samples.count * MemoryLayout<Int16>.size
        let dataSize = UInt32(min(pcmByteCount, Int(UInt32.max - 44)))
        let riffSize = dataSize + 36

        var out = Data(capacity: 44 + pcmByteCount)
        out.append(contentsOf: "RIFF".utf8)
        out.appendLittleEndian(riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        out.appendLittleEndian(UInt32(16))
        out.appendLittleEndian(UInt16(1))
        out.appendLittleEndian(channels)
        out.appendLittleEndian(sampleRate)
        out.appendLittleEndian(byteRate)
        out.appendLittleEndian(blockAlign)
        out.appendLittleEndian(bitsPerSample)
        out.append(contentsOf: "data".utf8)
        out.appendLittleEndian(dataSize)
        samples.withUnsafeBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                out.append(base.assumingMemoryBound(to: UInt8.self), count: Int(dataSize))
            }
        }
        return out
    }

    /// Cleanly strip wake word & leading/trailing punctuation from a refined (Parakeet / Apple Speech) transcript.
    public static func cleanRefinedTranscript(
        _ cloudText: String,
        wakeWord: String,
        capturedViaWakeWord: Bool
    ) -> String {
        var out = cloudText.trimmingCharacters(in: .whitespacesAndNewlines)
        if capturedViaWakeWord {
            // Single-utterance refinement clips: strip a leading wake word first so a wake word
            // mentioned later in the same command (e.g. "Benson, message Dad saying Hi, this is Benson")
            // never discards the command text before it.
            if let afterLeading = WakeAndSTTManager.stripLeadingWakeWord(in: out, wakeWord: wakeWord) {
                out = afterLeading
            } else if let afterWake = WakeAndSTTManager.extractAfterWakeWord(
                in: out,
                wakeWord: wakeWord,
                requireDirectAddress: true
            ), (!afterWake.isEmpty || out.split(whereSeparator: { $0.isWhitespace }).count <= 2) {
                out = afterWake
            } else {
                // When Apple Speech / Earlybird already confirmed the wake word, strip common fast-speech phonetic near-misses at start
                for nearMiss in WakeAndSTTManager.phoneticWakeNearMisses(for: wakeWord) {
                    if let range = out.range(of: nearMiss, options: [.caseInsensitive, .anchored]) {
                        let rightOK = range.upperBound == out.endIndex || !out[range.upperBound].isLetter
                        if rightOK {
                            out = String(out[range.upperBound...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                            break
                        }
                    }
                }
            }
        } else if !WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(out),
                  let afterWake = WakeAndSTTManager.extractAfterWakeWord(in: out, wakeWord: wakeWord, requireDirectAddress: true),
                  !afterWake.isEmpty {
            // Open-session phone-call / room chatter trim: strip leading chatter right before a direct "Jarvis, ..." address!
            out = afterWake
        } else if let afterLeading = WakeAndSTTManager.stripLeadingWakeWord(in: out, wakeWord: wakeWord) {
            // Even in open-session (or if Apple misheard "Jarvis" as "Java's"), strip a leading wake word cleanly!
            out = afterLeading
        }
        return out.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ",")))
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
