@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

/// How Benson understands the language people speak to it. There is no speech engine setting: Earlybird hears
/// the wake phrase, and commands are transcribed on this Mac by the Parakeet voice pack when it covers the
/// language, or by Apple's on-device speech recognition when it does not (Japanese, Arabic, Chinese, Korean,
/// Hindi, Turkish and others), so everyone is still understood.
///
/// The speech language is the first preferred macOS language. The voice pack is English (v2) when that language
/// is English, whatever else is listed, and Multilingual (Ultra) for the other languages it covers.
public struct SpeechLanguagePlan: Sendable, Equatable {
    /// The first preferred language as macOS gives it ("ja-JP"), or "en-US" when there is none.
    public let language: String
    /// Its two- or three-letter code ("ja").
    public let languageCode: String
    /// True when every preferred language is English.
    public let allEnglish: Bool
    /// The Apple speech locale that transcribes commands because the voice pack does not cover the language, or
    /// nil when the voice pack covers it (or Apple has no recognizer for it either).
    public let appleCommandLocale: String?

    /// Languages Parakeet Ultra (multilingual) transcribes. Parakeet v2 is English only.
    public static let parakeetUltraLanguages: Set<String> = [
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt", "mt", "pl", "pt",
        "ro", "ru", "sk", "sl", "es", "sv", "uk"
    ]

    /// True when the voice pack transcribes commands (the language is one Parakeet covers).
    public var usesVoicePack: Bool { appleCommandLocale == nil }

    /// The two-letter code of a BCP-47 identifier ("pt-BR" -> "pt", "zh-Hans-CN" -> "zh").
    public static func languageCode(of identifier: String) -> String {
        let lower = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return String(lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "en")
    }

    /// Works out the plan from the preferred languages. `appleLocale` returns the Apple recognizer locale that
    /// best matches a language identifier, or nil when Apple has none.
    public static func resolve(
        preferredLanguages: [String],
        appleLocale: (String) -> String?
    ) -> SpeechLanguagePlan {
        let languages = preferredLanguages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let first = languages.first ?? "en-US"
        let code = languageCode(of: first)
        let allEnglish = languages.isEmpty || languages.allSatisfy { languageCode(of: $0) == "en" }
        let apple = parakeetUltraLanguages.contains(code) ? nil : appleLocale(first)
        return SpeechLanguagePlan(language: first, languageCode: code, allEnglish: allEnglish, appleCommandLocale: apple)
    }

    /// True when the first preferred language is English, whatever else the Mac lists.
    public var primaryIsEnglish: Bool { languageCode == "en" }

    /// The voice pack to use, decided by the first preferred language alone. English gets v2 (the owner's
    /// dictation recipe, and better than Ultra on commands and names in every English region measured), even when
    /// other languages are listed and even when only Ultra is downloaded: then v2 is downloaded and Ultra stands in
    /// until it is ready (`stopgapChoice`). Any other language Parakeet covers gets Ultra.
    public func parakeetChoice(hasV2Cached: Bool, hasUltraCached: Bool) -> ParakeetModelChoice {
        primaryIsEnglish ? .englishV2 : .multilingualUltra
    }

    /// The model to transcribe with while the chosen one downloads: Ultra for an English speaker who only has
    /// Ultra so far, else nil (nothing better is on disk).
    public func stopgapChoice(hasV2Cached: Bool, hasUltraCached: Bool) -> ParakeetModelChoice? {
        guard parakeetChoice(hasV2Cached: hasV2Cached, hasUltraCached: hasUltraCached) == .englishV2,
              !hasV2Cached, hasUltraCached else { return nil }
        return .multilingualUltra
    }

    /// The language's name in English ("Japanese"), for Settings and diagnostics.
    public var languageName: String {
        Locale(identifier: "en_US").localizedString(forLanguageCode: languageCode) ?? language
    }

    /// One line for diagnostics, without anything personal ("Earlybird + Parakeet", "Earlybird + Apple Speech (ja-JP)").
    public var summary: String {
        if let appleCommandLocale { return "Earlybird + Apple Speech (\(appleCommandLocale))" }
        return "Earlybird + Parakeet"
    }

    /// The plan for this Mac's preferred languages, worked out once per launch.
    public static let current: SpeechLanguagePlan = resolve(
        preferredLanguages: Locale.preferredLanguages,
        appleLocale: AppleSpeechCommandTranscriber.bestLocale(for:)
    )
}

/// Transcribes the audio of one command with Apple's speech recognition in a given language, on this Mac when
/// the language has an on-device model (which recent macOS versions have for most languages). Used only for
/// languages the voice pack does not cover. Needs the Speech Recognition permission.
public enum AppleSpeechCommandTranscriber {
    /// The label in the activity log.
    public static let label = "Apple Speech"

    /// The Apple recognizer locale for a language identifier: the same locale, else one with the same language.
    public static func bestLocale(for identifier: String) -> String? {
        let supported = SFSpeechRecognizer.supportedLocales().map(\.identifier)
        return bestLocale(for: identifier, supported: supported)
    }

    /// Pure version of `bestLocale(for:)`.
    public static func bestLocale(for identifier: String, supported: [String]) -> String? {
        func norm(_ s: String) -> String { s.replacingOccurrences(of: "_", with: "-").lowercased() }
        let wanted = norm(identifier)
        if let exact = supported.first(where: { norm($0) == wanted }) { return exact }
        let parts = wanted.split(separator: "-").map(String.init)
        let code = parts.first ?? wanted
        // "zh-Hans-CN" prefers a Simplified Chinese locale; a region match wins over any other.
        if let region = parts.last, parts.count >= 2,
           let sameRegion = supported.first(where: { candidate in
               let n = norm(candidate)
               return n.hasPrefix(code + "-") && n.hasSuffix("-" + region)
           }) {
            return sameRegion
        }
        if parts.count >= 2,
           let sameScript = supported.first(where: { norm($0).hasPrefix(code + "-" + parts[1]) }) {
            return sameScript
        }
        return supported.first(where: { norm($0) == code || norm($0).hasPrefix(code + "-") })
    }

    /// Transcribes 16 kHz mono samples. `.unavailable` when the permission is missing, the recognizer is not
    /// available, or it did not finish in time.
    public static func transcribeOutcome(
        pcm16k: [Int16],
        localeIdentifier: String,
        contextualStrings: [String],
        timeout: TimeInterval = 6
    ) async -> TranscriptionOutcome {
        await transcribeWithConfidence(
            pcm16k: pcm16k,
            localeIdentifier: localeIdentifier,
            contextualStrings: contextualStrings,
            timeout: timeout
        ).outcome
    }

    /// The same, with the lowest segment confidence of the final result (nil when Apple gave none).
    public static func transcribeWithConfidence(
        pcm16k: [Int16],
        localeIdentifier: String,
        contextualStrings: [String],
        timeout: TimeInterval = 6
    ) async -> (outcome: TranscriptionOutcome, minConfidence: Float?) {
        guard pcm16k.count >= 1_600,
              SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              recognizer.isAvailable,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm16k.count)),
              let channel = buffer.floatChannelData?[0] else {
            return (.unavailable, nil)
        }
        buffer.frameLength = AVAudioFrameCount(pcm16k.count)
        for (i, sample) in pcm16k.enumerated() {
            channel[i] = Float(sample) / 32_768
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        request.taskHint = .dictation
        request.contextualStrings = Array(contextualStrings.prefix(50))
        request.append(buffer)
        request.endAudio()

        let started = Date()
        let box = OnceBox()
        let heard: Heard? = await withCheckedContinuation { (continuation: CheckedContinuation<Heard?, Never>) in
            box.set(continuation)
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let confidences = result.bestTranscription.segments.map(\.confidence).filter { $0 > 0 }
                    box.resume(Heard(text: result.bestTranscription.formattedString, minConfidence: confidences.min()))
                } else if error != nil {
                    box.resume(nil)
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                task.cancel()
                box.resume(nil)
            }
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        guard let heard else { return (.unavailable, nil) }
        let trimmed = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty ? .emptySilence(latencyMs: ms) : .text(trimmed, latencyMs: ms), heard.minConfidence)
    }

    private struct Heard: Sendable {
        let text: String
        let minConfidence: Float?
    }

    /// Resumes a continuation exactly once.
    private final class OnceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Heard?, Never>?
        private var finished = false

        func set(_ c: CheckedContinuation<Heard?, Never>) {
            lock.withLock { continuation = c }
        }

        func resume(_ value: Heard?) {
            let c: CheckedContinuation<Heard?, Never>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                let current = continuation
                continuation = nil
                return current
            }
            c?.resume(returning: value)
        }
    }
}
