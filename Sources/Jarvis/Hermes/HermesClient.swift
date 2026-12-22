import Foundation

public enum HermesError: Error, Equatable, LocalizedError, Sendable {
    case notConfigured
    case invalidAddress
    case insecureAddress
    case unreachable
    case timedOut
    case unauthorized
    case busy
    case runNotFound
    case lostInRestart
    case invalidResponse
    case server(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Wiz is not set up yet. Add the Hermes address and key in Settings, under Model & Keys."
        case .invalidAddress:
            return "The Wiz address is not a valid web address."
        case .insecureAddress:
            return "The Wiz address must start with https:// so your key is never sent unencrypted. Use the .ts.net address that \"tailscale serve\" prints."
        case .unreachable:
            return "Can't reach Wiz. Check that Tailscale is connected on this Mac and that the server is running."
        case .timedOut:
            return "Wiz did not answer in time. It may still have received the request, so check before asking again."
        case .unauthorized:
            return "Wiz rejected the key. Save the current API_SERVER_KEY in Settings, under Model & Keys."
        case .busy:
            return "Wiz is already working on as many tasks as the server allows. Try again when one finishes."
        case .runNotFound:
            return "The server no longer has this request."
        case .lostInRestart:
            return "The server restarted while Wiz was working on this. Part of it may be done, so ask Wiz to check before repeating it."
        case .invalidResponse:
            return "The address answered, but not like a Hermes API server."
        case .server(let status, let message):
            return message.isEmpty ? "Wiz returned an error (HTTP \(status))." : "Wiz returned an error (HTTP \(status)): \(message.prefix(240))"
        }
    }

    /// True when a run may well still be going and is worth asking about again.
    public var isTransient: Bool {
        switch self {
        case .unreachable, .timedOut: return true
        case .server(let status, _): return status >= 500
        default: return false
        }
    }

    /// True for failures the user fixes in Settings.
    public var isSettingsProblem: Bool {
        switch self {
        case .notConfigured, .invalidAddress, .insecureAddress, .unauthorized, .invalidResponse: return true
        default: return false
        }
    }
}

/// The address of a Hermes API server. HTTPS only, except on this Mac, so the key never crosses a network
/// in plaintext.
public struct HermesEndpoint: Equatable, Sendable {
    public let baseURL: URL

    public init(_ raw: String) throws {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw HermesError.notConfigured }
        if !text.contains("://") {
            let isLoopback = ["localhost", "127.0.0.1"].contains { text == $0 || text.hasPrefix($0 + ":") || text.hasPrefix($0 + "/") }
            text = (isLoopback ? "http://" : "https://") + text
        }
        guard var parts = URLComponents(string: text),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else {
            throw HermesError.invalidAddress
        }
        parts.query = nil
        parts.fragment = nil
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        for suffix in ["/v1", "/health"] where path.hasSuffix(suffix) {
            path.removeLast(suffix.count)
        }
        parts.path = path
        guard let url = parts.url else { throw HermesError.invalidAddress }
        switch url.scheme?.lowercased() {
        case "https": break
        case "http":
            guard CustomOpenAIClient.isLocalEndpoint(url) else { throw HermesError.insecureAddress }
        default: throw HermesError.invalidAddress
        }
        baseURL = url
    }

    public func url(_ path: String) -> URL {
        baseURL.appending(path: path)
    }
}

/// One line of progress from `GET /v1/runs/{id}/events`.
public struct HermesRunEvent: Equatable, Sendable {
    public let name: String
    public let sequence: Int?
    public let tool: String
    public let preview: String

    public var isTerminal: Bool {
        ["run.completed", "run.failed", "run.cancelled", "run.interrupted"].contains(name)
    }

    /// Reads one server-sent-event line. Hermes writes each event as a single `data:` line; ids, comments and
    /// keepalives carry nothing the payload does not already have.
    public init?(line: String) {
        guard line.hasPrefix("data:"),
              let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any],
              let name = json["event"] as? String else { return nil }
        self.name = name
        sequence = json["seq"] as? Int
        tool = json["tool"] as? String ?? ""
        preview = json["preview"] as? String ?? ""
    }
}

/// A command Hermes will not run until the user decides.
public struct HermesApproval: Equatable, Sendable {
    public let requestID: String?
    /// Set when the gateway owns sessions; it then accepts only an answer that names this exact execution.
    public let generation: Int?
    public let command: String
    public let detail: String

    public var key: String { requestID ?? command }

    func answer(approved: Bool) -> [String: Any] {
        var body: [String: Any] = ["choice": approved ? "once" : "deny"]
        if let requestID { body["request_id"] = requestID }
        if let generation { body["execution_generation"] = generation }
        return body
    }
}

/// The pollable state of a run from `GET /v1/runs/{id}`.
public struct HermesRunStatus: Equatable, Sendable {
    public enum State: String, Sendable {
        case queued, running, stopping, completed, failed, cancelled, interrupted, unknown
        case waitingForApproval = "waiting_for_approval"
    }

    public let state: State
    public let output: String
    public let error: String
    public let approval: HermesApproval?
    public let admissionID: String?
    public let generation: Int?

    public var isTerminal: Bool {
        switch state {
        case .completed, .failed, .cancelled, .interrupted: return true
        default: return false
        }
    }

    init(json: [String: Any]) throws {
        guard let raw = json["status"] as? String else { throw HermesError.invalidResponse }
        // A state added by a later Hermes is treated as still working, never as finished.
        state = State(rawValue: raw) ?? .running
        output = json["output"] as? String ?? ""
        error = json["error"] as? String ?? ""
        admissionID = json["admission_id"] as? String
        generation = json["execution_generation"] as? Int

        let prompts = json["pending_controls"] as? [[String: Any]] ?? []
        if let prompt = prompts.first(where: { $0["kind"] as? String == "approval" }) {
            approval = HermesApproval(
                requestID: prompt["prompt_id"] as? String,
                generation: prompt["execution_generation"] as? Int ?? generation,
                command: prompt["command"] as? String ?? "",
                detail: prompt["description"] as? String ?? ""
            )
        } else if state == .waitingForApproval, let request = json["approval"] as? [String: Any] {
            approval = HermesApproval(
                requestID: request["request_id"] as? String,
                generation: generation,
                command: request["command"] as? String ?? "",
                detail: request["description"] as? String ?? ""
            )
        } else {
            approval = nil
        }
    }
}

/// Client for the API server of a Hermes Agent gateway (`/v1/runs` and `/api/jobs`).
public struct HermesClient: Sendable {
    /// Names this Mac's conversation. Hermes keeps its history on the server, so follow-up questions work.
    static let conversationKey = "benson-mac"

    static let instructions = """
    The user is asking from their Mac through Benson, a voice assistant. Your reply is shown on a small card and may \
    be read aloud, so lead with the answer and keep it to a few plain sentences unless they ask for detail. You \
    cannot see or control their Mac from here.
    """

    /// Refuses redirects, so the key only ever goes to the saved address. The idle timeout is longer than the
    /// 10 second keepalive Hermes sends, so a dead connection is noticed while a quiet one is not.
    private static let session = LLMNetworking.makeHardenedSession(requestTimeout: 45, resourceTimeout: 86_400)

    public let endpoint: HermesEndpoint
    private let apiKey: String

    public init(address: String, apiKey: String?) throws {
        endpoint = try HermesEndpoint(address)
        guard let apiKey, !apiKey.isEmpty else { throw HermesError.notConfigured }
        self.apiKey = apiKey
    }

    // MARK: - Requests

    /// Checks the address and the key, and returns the server's Hermes version.
    public func checkConnection() async throws -> String {
        let capabilities = try await object(for: request("GET", "v1/capabilities"))
        guard capabilities["platform"] as? String == "hermes-agent" else { throw HermesError.invalidResponse }
        let health = try await object(for: request("GET", "health"))
        return health["version"] as? String ?? ""
    }

    /// Starts a run and returns its id. A retry with the same key returns the original run, never a second one.
    public func startRun(_ prompt: String, idempotencyKey: String) async throws -> String {
        var post = try request("POST", "v1/runs", body: ["input": prompt, "instructions": Self.instructions])
        post.setValue(Self.conversationKey, forHTTPHeaderField: "X-Hermes-Session-Key")
        post.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        guard let runID = try await object(for: post)["run_id"] as? String,
              runID.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
            throw HermesError.invalidResponse
        }
        return runID
    }

    public func status(of runID: String) async throws -> HermesRunStatus {
        try HermesRunStatus(json: await object(for: request("GET", "v1/runs/\(runID)")))
    }

    public func stop(_ runID: String) async throws {
        _ = try await object(for: request("POST", "v1/runs/\(runID)/stop", body: [:]))
    }

    public func answer(_ approval: HermesApproval, of runID: String, approved: Bool) async throws {
        _ = try await object(for: request("POST", "v1/runs/\(runID)/approval", body: approval.answer(approved: approved)))
    }

    /// Acknowledges a run the server lost in a restart. Until then Hermes holds back every later request in
    /// the same conversation.
    public func acknowledgeLostRun(_ runID: String, status: HermesRunStatus) async throws {
        guard let admissionID = status.admissionID, let generation = status.generation else { return }
        _ = try await object(for: request("POST", "v1/runs/\(runID)/resolve-unknown", body: [
            "admission_id": admissionID, "execution_generation": generation
        ]))
    }

    /// Hands a task to the Hermes scheduler, which runs it once and sends the answer to Telegram.
    public func startBackgroundJob(_ prompt: String) async throws {
        _ = try await object(for: request("POST", "api/jobs", body: Self.backgroundJob(prompt)))
    }

    /// "in 1m" is the one-shot form: Hermes reads a bare "1m" as "every minute".
    static func backgroundJob(_ prompt: String) -> [String: Any] {
        ["name": "Benson: \(prompt.prefix(60))", "prompt": prompt, "schedule": "in 1m", "repeat": 1, "deliver": "telegram"]
    }

    /// Progress of a run, resuming after `sequence`. Ends when the run or the connection does, so the caller
    /// asks for the status afterwards.
    public func events(of runID: String, after sequence: Int?) -> AsyncThrowingStream<HermesRunEvent, Error> {
        AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    var get = try request("GET", "v1/runs/\(runID)/events")
                    get.timeoutInterval = 45
                    get.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let sequence { get.setValue(String(sequence), forHTTPHeaderField: "Last-Event-ID") }
                    let (bytes, response) = try await Self.session.bytes(for: get)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else { throw Self.failure(status: status, body: Data(), key: apiKey) }
                    for try await line in bytes.lines {
                        guard let event = HermesRunEvent(line: line) else { continue }
                        continuation.yield(event)
                        if event.isTerminal { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.mapped(error))
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    // MARK: - Shared context (the wiz-context plugin)

    /// False when the server does not have the plugin.
    func report(_ activity: HermesActivity) async throws -> Bool {
        try await sharedContext(request("POST", "v1/wiz/activity", body: [
            "id": activity.id,
            "request": PrivacyRedactor.redactText(activity.request),
            "reply": PrivacyRedactor.redactText(activity.reply),
            "state": activity.isFinished ? "done" : "stopped"
        ])) != nil
    }

    /// The latest things the user discussed with Wiz, oldest first, or nil when the server does not have the plugin.
    func sharedNotes() async throws -> [HermesNote]? {
        guard let json = try await sharedContext(request("GET", "v1/wiz/activity")) else { return nil }
        return (json["entries"] as? [[String: Any]] ?? []).compactMap(HermesNote.init(json:))
    }

    private func sharedContext(_ request: URLRequest) async throws -> [String: Any]? {
        do {
            return try await object(for: request)
        } catch HermesError.runNotFound, HermesError.server(status: 404, message: _) {
            return nil
        }
    }

    // MARK: - Transport

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) throws -> URLRequest {
        var request = URLRequest(url: endpoint.url(path))
        request.httpMethod = method
        request.timeoutInterval = 12
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func object(for request: URLRequest) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            throw Self.mapped(error)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Self.failure(status: status, body: data, key: apiKey) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HermesError.invalidResponse
        }
        return json
    }

    static func mapped(_ error: Error) -> Error {
        if error is HermesError || error is CancellationError { return error }
        guard let urlError = error as? URLError else { return HermesError.unreachable }
        switch urlError.code {
        case .cancelled: return CancellationError()
        case .timedOut, .networkConnectionLost: return HermesError.timedOut
        default: return HermesError.unreachable
        }
    }

    static func failure(status: Int, body: Data, key: String) -> HermesError {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let detail = json?["error"] as? [String: Any]
        switch status {
        case 401, 403: return .unauthorized
        case 404 where detail?["code"] as? String == "run_not_found" || body.isEmpty: return .runNotFound
        case 429: return .busy
        // Tailscale answered for the server, but nothing is listening behind it.
        case 502, 504: return .unreachable
        default:
            let message = detail?["message"] as? String ?? json?["error"] as? String ?? ""
            return .server(status: status, message: LLMNetworking.scrubErrorBody(message, secretKey: key))
        }
    }
}
