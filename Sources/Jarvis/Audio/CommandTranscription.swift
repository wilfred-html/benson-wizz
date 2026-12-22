import AppKit
import Carbon
import FluidAudio
import Foundation

// MARK: - Local recognition results

/// One word the voice pack recognized, with where it sits in the clip (seconds from the clip's start) and the
/// lowest confidence of its tokens.
public struct RecognizedWord: Sendable, Equatable {
    public let text: String
    public let start: Double
    public let end: Double
    public let confidence: Float

    public init(text: String, start: Double, end: Double, confidence: Float) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
    }
}

/// One pass of the voice pack over a clip.
public struct LocalTranscription: Sendable, Equatable {
    /// The model's own text (punctuation and capitals included, wake word not removed).
    public var text: String
    public var words: [RecognizedWord]
    /// Lowest token confidence over the whole pass (nil when the model gave none).
    public var minTokenConfidence: Float?
    public var latencyMs: Int
    /// "Parakeet v2", "Parakeet Ultra".
    public var engine: String

    public init(text: String, words: [RecognizedWord], minTokenConfidence: Float?, latencyMs: Int, engine: String) {
        self.text = text
        self.words = words
        self.minTokenConfidence = minTokenConfidence
        self.latencyMs = latencyMs
        self.engine = engine
    }

    /// Groups SentencePiece tokens into words the way the model's text splits them: a token starting with the
    /// word marker (or a space) begins a word, and the rest (sub-words and punctuation) join the current one.
    public static func words(from tokens: [TokenTiming]) -> [RecognizedWord] {
        var out: [RecognizedWord] = []
        var text = ""
        var start = 0.0
        var end = 0.0
        var conf: Float = 1
        func flush() {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                out.append(RecognizedWord(text: trimmed, start: start, end: end, confidence: conf))
            }
        }
        for token in tokens {
            let piece = token.token
            if piece.isEmpty || piece == "<blank>" || piece == "<pad>" { continue }
            let startsWord = piece.hasPrefix("▁") || piece.hasPrefix(" ") || text.isEmpty
            if startsWord {
                flush()
                text = String(piece.drop(while: { $0 == "▁" || $0 == " " }))
                start = token.startTime
                conf = token.confidence
            } else {
                text += piece
                conf = min(conf, token.confidence)
            }
            end = token.endTime
        }
        flush()
        return out
    }
}

// MARK: - Cutting the wake word out of the audio

/// Where the spoken wake phrase ends, from the voice pack's own word timings, so the command can be heard again
/// without it. Parakeet hears "Benson, switch to Slack" as a name followed by a verb and writes "Benson switched to
/// Slack"; heard without the name, the same audio gives "Switch to Slack". The cut has to be exact: 120 ms early
/// leaves part of the name, 150 ms late eats the first word (the speech tests).
public enum WakeWordAudioCut {
    /// Seconds into the clip where the wake phrase ends, or nil when the pass does not address Benson (no cut; the
    /// wake word is then only taken off the text). `words` come from one pass over the clip. `leadingOnly`: only a
    /// wake phrase at the very start counts (speech that was not captured through the wake word).
    public static func wakeEndSeconds(words: [RecognizedWord], wakeWord: String, leadingOnly: Bool = false) -> Double? {
        guard words.count >= 2 else { return nil }
        let (text, spans) = joined(words)
        guard let range = WakeAndSTTManager.addressingWakeRange(in: text, wakeWord: wakeWord, leadingOnly: leadingOnly) else {
            return nil
        }
        let endOffset = text.distance(from: text.startIndex, to: range.upperBound)
        guard let index = spans.lastIndex(where: { $0.lowerBound < endOffset }), index + 1 < words.count else {
            return nil
        }
        return words[index].end
    }

    /// The words joined as the model's text, and where each one sits in it.
    private static func joined(_ words: [RecognizedWord]) -> (text: String, spans: [Range<Int>]) {
        var text = ""
        var spans: [Range<Int>] = []
        for word in words {
            if !text.isEmpty { text += " " }
            let lower = text.count
            text += word.text
            spans.append(lower..<text.count)
        }
        return (text, spans)
    }

    /// Where a pass over open-mic speech addresses Benson, and what follows. As strict as a sleeping Benson: a mention
    /// ("the Benson team") is not an address, nor is the name alone. The voice pack also writes the comma after a name
    /// that is called ("... a mess Benson, email Siobhan"), which counts when a command follows it.
    public static func directAddress(words: [RecognizedWord], wakeWord: String) -> (startSeconds: Double, command: String)? {
        guard words.count >= 2 else { return nil }
        let (text, spans) = joined(words)
        guard !WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(text),
              let range = WakeAndSTTManager.directAddressWakeRange(in: text, wakeWord: wakeWord, requireNonEmptyRemainder: true) else {
            return nil
        }
        let command: String
        if case .direct(let said) = WakeAndSTTManager.classifyDormantWake(in: text, wakeWord: wakeWord) {
            command = said
        } else {
            let rest = text[range.upperBound...]
            command = rest.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            guard rest.first == ",", OpenMicAddressee.assess(command) == .addressed else { return nil }
        }
        guard !command.isEmpty else { return nil }
        let offset = text.distance(from: text.startIndex, to: range.lowerBound)
        guard let index = spans.firstIndex(where: { $0.upperBound > offset }) else { return nil }
        return (words[index].start, command)
    }

    /// The same cut in samples from the clip's start (16 kHz), or nil when it would leave under 0.3 s.
    public static func cutSamples(words: [RecognizedWord], wakeWord: String, clipSamples: Int, leadingOnly: Bool = false) -> Int? {
        guard let seconds = wakeEndSeconds(words: words, wakeWord: wakeWord, leadingOnly: leadingOnly) else { return nil }
        let cut = Int((seconds * 16_000).rounded())
        guard cut > 0, clipSamples - cut >= 4_800 else { return nil }
        return cut
    }
}

// MARK: - Transcription modes

/// Voice > Transcription: where commands are turned into text. The wake word and the live preview are always
/// heard on this Mac.
public enum TranscriptionMode: String, CaseIterable, Identifiable, Sendable {
    /// Parakeet (or Apple's recognizer in a language Parakeet does not cover) on this Mac.
    case local
    /// On this Mac first; speech the voice pack is unsure about also goes to the cloud.
    case hybrid
    /// Every command goes to the cloud; this Mac's text is the fallback.
    case cloud

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .local: return "On this Mac"
        case .hybrid: return "Hybrid"
        case .cloud: return "Cloud"
        }
    }

    public var detail: String {
        switch self {
        case .local: return "Free and private."
        case .hybrid: return "Sends only unclear speech to the cloud."
        case .cloud: return "Most accurate. Sends all your speech."
        }
    }

    public var sendsAudio: Bool { self != .local }

    public static let defaultsKey = "jarvis.transcriptionMode"
}

/// The cloud speech-to-text service a saved key unlocks, in order of preference.
public enum CloudTranscriptionProvider: String, CaseIterable, Sendable {
    /// ElevenLabs Scribe v3 through OpenRouter: the most accurate cloud model measured on Benson's commands
    /// (1.5% word errors, 15 of 216 names missed, against 2.7% and 27 on this Mac).
    case openRouter
    /// OpenAI's current file transcription model.
    case openAI
    /// Whisper large v3 on Groq (the full model: the turbo one measured worse than local Parakeet).
    case groq

    public var label: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .openAI: return "OpenAI"
        case .groq: return "Groq"
        }
    }

    public var model: String {
        switch self {
        case .openRouter: return "elevenlabs/scribe-v3"
        case .openAI: return "gpt-transcribe"
        case .groq: return "whisper-large-v3"
        }
    }

    public var endpoint: URL {
        switch self {
        case .openRouter: return URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!
        case .openAI: return URL(string: "https://api.openai.com/v1/audio/transcriptions")!
        case .groq: return URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
        }
    }

    /// List price per second of audio, used when the service reports no cost: OpenRouter's listed Scribe v3 price
    /// ($0.20 an hour), OpenAI's $0.0045 a minute, Groq's $0.111 an hour (December 2026).
    public var usdPerSecond: Double {
        switch self {
        case .openRouter: return 0.0000555555555556
        case .openAI: return 0.000075
        case .groq: return 0.111 / 3600
        }
    }

    /// Groq bills at least 10 seconds per request.
    public var minimumBilledSeconds: Double {
        self == .groq ? 10 : 0
    }

    public var keychainAccount: KeychainStore.Account {
        switch self {
        case .openRouter: return .openRouter
        case .openAI: return .openAI
        case .groq: return .groq
        }
    }

    public func estimatedCostUSD(seconds: Double) -> Double {
        max(seconds, minimumBilledSeconds) * usdPerSecond
    }
}

/// Pure rules for when a command's audio may leave the Mac.
public enum CloudTranscriptionPolicy {
    /// Hybrid sends a command when the voice pack's lowest token confidence is below this. Measured on Benson's
    /// commands: about 27% of them go to the cloud, for cloud-only accuracy (the speech tests).
    public static let hybridConfidenceThreshold: Float = 0.70
    /// How long the cloud text is waited for before this Mac's text is used. Scribe v3 answered in 1.14 s
    /// (median) and 1.58 s (90th percentile).
    public static let timeoutSeconds: Double = 2.5

    /// The service a saved key unlocks: OpenRouter first, then OpenAI, then Groq.
    public static func provider(hasOpenRouterKey: Bool, hasOpenAIKey: Bool, hasGroqKey: Bool) -> CloudTranscriptionProvider? {
        if hasOpenRouterKey { return .openRouter }
        if hasOpenAIKey { return .openAI }
        if hasGroqKey { return .groq }
        return nil
    }

    /// Why a command goes to the cloud (written to the activity log).
    public enum SendReason: Equatable, Sendable {
        case cloudMode
        case hybridLowConfidence(Float)
        /// Hybrid, and this Mac produced no text or no confidence for it.
        case hybridNoLocalResult

        public var logText: String {
            switch self {
            case .cloudMode: return "cloud mode"
            case .hybridLowConfidence(let c): return String(format: "hybrid, lowest word confidence %.2f", c)
            case .hybridNoLocalResult: return "hybrid, no local result"
            }
        }
    }

    /// Why a command stays on this Mac although a cloud mode is chosen.
    public enum KeepLocalReason: Equatable, Sendable {
        case localMode
        case confident
        case noKey
        case secureField
        case dailyLimit
        case tooShort

        public var logText: String? {
            switch self {
            case .localMode, .confident: return nil
            case .noKey: return nil
            case .secureField: return "a password field is in use"
            case .dailyLimit: return "today's spending limit is reached"
            case .tooShort: return "too short to send"
            }
        }
    }

    public enum Decision: Equatable, Sendable {
        case keepLocal(KeepLocalReason)
        case send(CloudTranscriptionProvider, SendReason)
    }

    /// `localConfidence`: the local pass's lowest token confidence, nil when it gave none. `localHasText`: the
    /// local pass produced words.
    public static func decide(
        mode: TranscriptionMode,
        provider: CloudTranscriptionProvider?,
        localConfidence: Float?,
        localHasText: Bool,
        audioSamples: Int,
        secureFieldFocused: Bool,
        overDailyLimit: Bool
    ) -> Decision {
        guard mode.sendsAudio else { return .keepLocal(.localMode) }
        guard let provider else { return .keepLocal(.noKey) }
        // Checked before anything else that could send: never while a password is being typed.
        if secureFieldFocused { return .keepLocal(.secureField) }
        guard audioSamples >= 4_800 else { return .keepLocal(.tooShort) }
        if overDailyLimit { return .keepLocal(.dailyLimit) }
        switch mode {
        case .local:
            return .keepLocal(.localMode)
        case .cloud:
            return .send(provider, .cloudMode)
        case .hybrid:
            guard localHasText, let confidence = localConfidence else {
                return .send(provider, .hybridNoLocalResult)
            }
            if confidence < hybridConfidenceThreshold {
                return .send(provider, .hybridLowConfidence(confidence))
            }
            return .keepLocal(.confident)
        }
    }
}

// MARK: - Cloud client

/// Sends one command's audio to a cloud speech-to-text service and reads the text back.
///
/// - OpenRouter: `POST /api/v1/audio/transcriptions` with JSON `{model, input_audio: {data, format}, language}`
///   and the reply `{text, usage: {cost, seconds}}` (openrouter.ai/docs/api/api-reference/stt/create-transcription,
///   checked December 2026). No `provider` routing fields, as in the measurement.
/// - OpenAI and Groq: the OpenAI-style multipart upload to `/v1/audio/transcriptions`.
public final class CloudTranscriptionClient: @unchecked Sendable {
    public static let shared = CloudTranscriptionClient()

    public struct Response: Sendable, Equatable {
        public var text: String
        /// What the service reported, else nil.
        public var reportedCostUSD: Double?
    }

    public enum Failure: Error, Equatable, Sendable {
        case http(Int)
        case network(String)
        case invalidResponse
    }

    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 20
            config.waitsForConnectivity = false
            config.httpCookieStorage = nil
            config.urlCache = nil
            self.session = URLSession(configuration: config)
        }
    }

    /// One request. `endpoint` replaces the provider's own URL (tests point it at a local mock server).
    public func transcribe(
        pcm16k: [Int16],
        provider: CloudTranscriptionProvider,
        apiKey: String,
        languageCode: String?,
        endpoint: URL? = nil
    ) async -> Result<Response, Failure> {
        let wav = TranscriptHelpers.wrapPCM16kMonoInWAV(pcm16k)
        let request = Self.makeRequest(
            wav: wav,
            provider: provider,
            apiKey: apiKey,
            languageCode: languageCode,
            endpoint: endpoint ?? provider.endpoint
        )
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { return .failure(.http(status)) }
            guard let parsed = Self.parseResponse(data) else { return .failure(.invalidResponse) }
            return .success(parsed)
        } catch {
            return .failure(.network((error as NSError).localizedDescription))
        }
    }

    /// The request for one clip (pure, so the format is tested without a network).
    public static func makeRequest(
        wav: Data,
        provider: CloudTranscriptionProvider,
        apiKey: String,
        languageCode: String?,
        endpoint: URL
    ) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let language = languageCode.map { $0.lowercased() }.flatMap { $0.count == 2 ? $0 : nil }
        switch provider {
        case .openRouter:
            var body: [String: Any] = [
                "model": provider.model,
                "input_audio": ["data": wav.base64EncodedString(), "format": "wav"]
            ]
            if let language { body["language"] = language }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(OpenRouterCatalog.appReferer, forHTTPHeaderField: "HTTP-Referer")
            request.setValue(OpenRouterCatalog.appTitle, forHTTPHeaderField: "X-Title")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        case .openAI, .groq:
            let boundary = "BensonBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            var fields: [(String, String)] = [("model", provider.model), ("response_format", "json"), ("temperature", "0")]
            if let language { fields.append(("language", language)) }
            request.httpBody = multipartBody(wav: wav, fields: fields, boundary: boundary)
        }
        return request
    }

    static func multipartBody(wav: Data, fields: [(String, String)], boundary: String) -> Data {
        var body = Data(capacity: wav.count + 512)
        let crlf = "\r\n"
        for (name, value) in fields {
            body.append(Data("--\(boundary)\(crlf)".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\(crlf)\(crlf)".utf8))
            body.append(Data("\(value)\(crlf)".utf8))
        }
        body.append(Data("--\(boundary)\(crlf)".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"command.wav\"\(crlf)".utf8))
        body.append(Data("Content-Type: audio/wav\(crlf)\(crlf)".utf8))
        body.append(wav)
        body.append(Data("\(crlf)--\(boundary)--\(crlf)".utf8))
        return body
    }

    /// `{"text": "...", "usage": {"cost": 0.0002}}` (OpenRouter) or `{"text": "..."}` (OpenAI, Groq). Nil when
    /// there is no text field. Whisper's silence phrases ("Thank you.") count as no speech.
    public static func parseResponse(_ data: Data) -> Response? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["text"] as? String else { return nil }
        var cost: Double?
        if let usage = object["usage"] as? [String: Any] {
            cost = (usage["cost"] as? NSNumber)?.doubleValue
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = text.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        let silencePhrases: Set<String> = ["", "you", "thank you", "thanks for watching", "bye"]
        return Response(text: silencePhrases.contains(bare) ? "" : text, reportedCostUSD: cost)
    }
}

// MARK: - Secure input

public enum SecureInputGuard {
    /// True while a password is being typed anywhere (Secure Event Input is on), or the focused control in the
    /// app in front is a secure text field. No command audio is sent to the cloud then.
    @MainActor
    public static func isSecureFieldFocused() -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication else { return false }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.15)
        var role: CFTypeRef?
        var subrole: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        _ = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        return (role as? String) == "AXSecureTextField" || (subrole as? String) == "AXSecureTextField"
    }
}

// MARK: - One command, start to finish

/// This Mac's pass over one command: the voice pack on the whole utterance (the wake word cut out of the audio),
/// or Apple's recognizer in a language the voice pack does not cover.
public struct LocalCommandPass: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case text
        /// The engine ran and heard no words.
        case silence
        /// No engine could run (voice pack missing, no permission, failure).
        case unavailable
    }

    public var status: Status
    /// The command text, wake word removed.
    public var text: String
    public var minConfidence: Float?
    /// Engine time, both passes included.
    public var latencyMs: Int
    public var engine: String
    /// The audio the text came from, with the wake word cut out: what the cloud gets.
    public var audio: [Int16]
    /// Where the wake word ended in the window (samples from its start), when it was cut.
    public var wakeCutSamples: Int?
    /// Samples of the window this pass covered.
    public var windowSamples: Int

    public static func unavailable(windowSamples: Int, audio: [Int16]) -> LocalCommandPass {
        LocalCommandPass(status: .unavailable, text: "", minConfidence: nil, latencyMs: 0, engine: "", audio: audio,
                         wakeCutSamples: nil, windowSamples: windowSamples)
    }
}

/// The text a command is acted on with.
public struct FinalCommandTranscript: Sendable, Equatable {
    /// Empty when nothing was said (the command is dropped).
    public var text: String
    /// What produced it, for the activity log: "Parakeet v2", "Scribe v3 via OpenRouter", "Earlybird".
    public var label: String
    public var latencyMs: Int
    public var isSilence: Bool
    public var usedCloud: Bool
}

@MainActor
public enum CommandTranscriber {
    /// Where cloud keys come from (the Keychain). Tests replace it so they never read a real key.
    static var loadKey: (CloudTranscriptionProvider) -> String? = { KeychainStore.load($0.keychainAccount) }
    /// Whether a password field is in use. Tests replace it.
    static var isSecureFieldFocused: () -> Bool = { SecureInputGuard.isSecureFieldFocused() }
    /// The service's own URL unless set (tests point it at a local mock server).
    static var endpointOverride: URL?
    static var client = CloudTranscriptionClient.shared

    /// Words after the wake word, as the cleanup leaves them.
    private static func clean(_ text: String, wakeWord: String, viaWakeWord: Bool) -> String {
        TranscriptHelpers.cleanRefinedTranscript(text, wakeWord: wakeWord, capturedViaWakeWord: viaWakeWord)
    }

    private static func hasWords(_ text: String) -> Bool {
        !text.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces)).isEmpty
    }

    /// True when a pass without the wake word has under six tenths of the words the pass with it had.
    nonisolated static func losesWords(_ text: String, comparedWith whole: String) -> Bool {
        let count = text.split(whereSeparator: \.isWhitespace).count
        let expected = whole.split(whereSeparator: \.isWhitespace).count
        return expected >= 1 && Double(count) < Double(expected) * 0.6
    }

    /// This Mac's pass over the command window. With the wake word in it, the voice pack first finds where the wake
    /// word ends (`knownWakeCut` skips that when an earlier pass of the same utterance already did), then hears the
    /// rest again on its own.
    public static func localPass(
        window: [Int16],
        viaWakeWord: Bool,
        wakeWord: String,
        knownWakeCut: Int?,
        appleLocale: String?,
        appleTerms: [String]
    ) async -> LocalCommandPass {
        if let appleLocale {
            let heard = await AppleSpeechCommandTranscriber.transcribeWithConfidence(
                pcm16k: window,
                localeIdentifier: appleLocale,
                contextualStrings: appleTerms
            )
            switch heard.outcome {
            case .text(let text, let ms):
                let cleaned = clean(text, wakeWord: wakeWord, viaWakeWord: viaWakeWord)
                return LocalCommandPass(status: hasWords(cleaned) ? .text : .silence, text: cleaned,
                                        minConfidence: heard.minConfidence, latencyMs: ms,
                                        engine: AppleSpeechCommandTranscriber.label, audio: window,
                                        wakeCutSamples: nil, windowSamples: window.count)
            case .emptySilence(let ms):
                return LocalCommandPass(status: .silence, text: "", minConfidence: nil, latencyMs: ms,
                                        engine: AppleSpeechCommandTranscriber.label, audio: window,
                                        wakeCutSamples: nil, windowSamples: window.count)
            case .unavailable:
                return .unavailable(windowSamples: window.count, audio: window)
            }
        }

        let stt = ParakeetLocalSTT.shared
        if let cut = knownWakeCut, cut > 0, window.count - cut >= 4_800 {
            let rest = Array(window[cut...])
            guard let pass = await stt.transcribeDetailed(pcm16k: rest) else {
                return .unavailable(windowSamples: window.count, audio: window)
            }
            let cleaned = clean(pass.text, wakeWord: wakeWord, viaWakeWord: true)
            if hasWords(cleaned) {
                return LocalCommandPass(status: .text, text: cleaned,
                                        minConfidence: pass.minTokenConfidence, latencyMs: pass.latencyMs,
                                        engine: pass.engine, audio: rest, wakeCutSamples: cut, windowSamples: window.count)
            }
            // Nothing in it on its own: heard whole below.
        }

        guard let first = await stt.transcribeDetailed(pcm16k: window) else {
            return .unavailable(windowSamples: window.count, audio: window)
        }
        // Speech that starts by addressing Benson is heard again without the name. Only a wake-word capture may
        // cut after a name further in (after side talk); anything else only at the very start.
        let cut = WakeWordAudioCut.cutSamples(
            words: first.words,
            wakeWord: wakeWord,
            clipSamples: window.count,
            leadingOnly: !viaWakeWord
        )
        if let cut {
            let rest = Array(window[cut...])
            if let second = await stt.transcribeDetailed(pcm16k: rest) {
                var cleaned = clean(second.text, wakeWord: wakeWord, viaWakeWord: true)
                // Starting right on a word, the voice pack now and then hears nothing, or only a stray "Yeah" at the
                // end. Then the first pass, which heard the words behind the name, is right.
                let behindTheName = clean(first.text, wakeWord: wakeWord, viaWakeWord: true)
                if losesWords(cleaned, comparedWith: behindTheName) { cleaned = behindTheName }
                return LocalCommandPass(status: hasWords(cleaned) ? .text : .silence, text: cleaned,
                                        minConfidence: second.minTokenConfidence,
                                        latencyMs: first.latencyMs + second.latencyMs, engine: second.engine,
                                        audio: rest, wakeCutSamples: cut, windowSamples: window.count)
            }
        }
        let cleaned = clean(first.text, wakeWord: wakeWord, viaWakeWord: viaWakeWord)
        return LocalCommandPass(status: hasWords(cleaned) ? .text : .silence, text: cleaned,
                                minConfidence: first.minTokenConfidence, latencyMs: first.latencyMs,
                                engine: first.engine, audio: window, wakeCutSamples: nil, windowSamples: window.count)
    }

    /// The command's final text under the chosen transcription mode. `fallbackText`/`fallbackConfidence`: the live
    /// transcript (Earlybird), used only when no local engine could run.
    public static func finalize(
        local: LocalCommandPass,
        fallbackText: String,
        fallbackLabel: String,
        fallbackConfidence: Float?,
        wakeWord: String,
        viaWakeWord: Bool,
        languageCode: String
    ) async -> FinalCommandTranscript {
        let state = AppState.shared
        let localAvailable = local.status != .unavailable
        let localText = localAvailable ? local.text : fallbackText
        let localLabel = localAvailable ? local.engine : fallbackLabel
        let localIsSilence = local.status == .silence
        let base = FinalCommandTranscript(text: localIsSilence ? "" : localText, label: localLabel,
                                          latencyMs: local.latencyMs, isSilence: localIsSilence, usedCloud: false)

        let mode = state.transcriptionMode
        guard mode.sendsAudio else { return base }
        // Hybrid trusts this Mac's silence; Cloud sends every utterance.
        if mode == .hybrid && localIsSilence { return base }
        let provider = state.cloudTranscriptionProvider
        let decision = CloudTranscriptionPolicy.decide(
            mode: mode,
            provider: provider,
            localConfidence: localAvailable ? local.minConfidence : fallbackConfidence,
            localHasText: hasWords(localText),
            audioSamples: local.audio.count,
            secureFieldFocused: provider != nil && Self.isSecureFieldFocused(),
            overDailyLimit: SpendingGuard.isOverDailyLimit(todaySpendUSD: state.todaySpendUSD, dailyLimitUSD: state.dailySpendLimitUSD)
        )
        guard case .send(let chosen, let reason) = decision else {
            if case .keepLocal(let why) = decision, let note = why.logText {
                state.appendLog("Transcription stayed on this Mac: \(note)")
            }
            return base
        }
        guard let key = Self.loadKey(chosen), !key.isEmpty else { return base }

        let audio = local.audio
        let seconds = Double(audio.count) / 16_000
        let started = ContinuousClock.now
        let client = Self.client
        let endpoint = Self.endpointOverride
        let call = Task { @MainActor () -> CloudTranscriptionClient.Response? in
            let result = await client.transcribe(
                pcm16k: audio,
                provider: chosen,
                apiKey: key,
                languageCode: languageCode,
                endpoint: endpoint
            )
            let ms = Self.milliseconds(since: started)
            let late = Double(ms) > CloudTranscriptionPolicy.timeoutSeconds * 1000
                ? ", too late (after \(Int(CloudTranscriptionPolicy.timeoutSeconds * 1000)) ms), kept this Mac's text" : ""
            // One line per call in the activity log (and events.log): provider, model, latency, cost, reason.
            switch result {
            case .success(let response):
                let cost = response.reportedCostUSD ?? chosen.estimatedCostUSD(seconds: seconds)
                Self.recordCost(cost)
                state.appendLog("Cloud transcription: \(chosen.label) \(chosen.model), \(ms) ms, \(String(format: "$%.4f", cost)), \(reason.logText)\(late)")
                return response
            case .failure(let failure):
                state.appendLog("Cloud transcription: \(chosen.label) \(chosen.model), failed after \(ms) ms (\(Self.describe(failure))), $0, \(reason.logText); kept this Mac's text")
                return nil
            }
        }
        let response = await Self.value(of: call, timeoutSeconds: CloudTranscriptionPolicy.timeoutSeconds)
        let waitedMs = Self.milliseconds(since: started)
        guard let response else {
            var kept = base
            kept.latencyMs += waitedMs
            return kept
        }
        let cleaned = clean(response.text, wakeWord: wakeWord, viaWakeWord: viaWakeWord || local.wakeCutSamples != nil)
        guard hasWords(cleaned) else {
            // The cloud heard nothing: this Mac's words stand (Cloud mode), or the command is dropped.
            var kept = base
            kept.latencyMs += waitedMs
            if !hasWords(localText) { kept.isSilence = true; kept.text = "" }
            return kept
        }
        return FinalCommandTranscript(text: cleaned, label: "\(chosen.model) via \(chosen.label)",
                                      latencyMs: local.latencyMs + waitedMs, isSilence: false, usedCloud: true)
    }

    private static func recordCost(_ usd: Double) {
        guard usd > 0, usd.isFinite else { return }
        AppState.shared.recordUsage(inputTokens: 0, cachedReadTokens: 0, outputTokens: 0, estimatedUSD: usd)
    }

    private static func describe(_ failure: CloudTranscriptionClient.Failure) -> String {
        switch failure {
        case .http(let code): return "HTTP \(code)"
        case .network(let message): return message
        case .invalidResponse: return "unreadable reply"
        }
    }

    nonisolated static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return Int(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
    }

    /// The task's value if it arrives within `timeoutSeconds`, else nil. The task keeps running either way (a late
    /// answer still has its cost recorded and logged).
    nonisolated static func value<T: Sendable>(of task: Task<T?, Never>, timeoutSeconds: Double) async -> T? {
        let once = ResumeOnce<T?>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            once.set(continuation)
            Task {
                once.resume(await task.value)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeoutSeconds) * 1_000_000_000))
                once.resume(nil)
            }
        }
    }
}

/// Resumes a continuation exactly once.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var pending: T?
    private var hasPending = false
    private var finished = false

    func set(_ continuation: CheckedContinuation<T, Never>) {
        let ready: T? = lock.withLock {
            if hasPending, !finished {
                finished = true
                return pending
            }
            self.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(returning: ready) }
    }

    func resume(_ value: T) {
        let target: CheckedContinuation<T, Never>? = lock.withLock {
            guard !finished else { return nil }
            guard let c = continuation else {
                if !hasPending { pending = value; hasPending = true }
                return nil
            }
            finished = true
            continuation = nil
            return c
        }
        target?.resume(returning: value)
    }
}
