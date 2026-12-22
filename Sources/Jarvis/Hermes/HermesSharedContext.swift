import Combine
import Foundation

/// Something Benson did on this Mac, for Wiz to know about.
public struct HermesActivity: Equatable, Sendable {
    /// Also keeps a report that is sent twice from being logged twice.
    public let id: String
    public let request: String
    public let reply: String
    public let isFinished: Bool

    /// Reads a finished task from Benson's own session memory, or nil when it left nothing there: speech that was
    /// not meant for Benson is taken out of the memory again, so it never reaches the server.
    /// - Parameter start: how many messages the session had when the task began.
    static func task(_ command: String, in messages: [ConversationMessage], from start: Int) -> HermesActivity? {
        func isCommand(_ message: ConversationMessage) -> Bool {
            message.role == .user && message.text.hasPrefix("USER COMMAND:")
        }
        // A long session is compacted, which moves every index: the last command is then this task's.
        let first = messages.count > start
            ? messages.indices.first { $0 >= start && isCommand(messages[$0]) }
            : (messages.first?.text.hasPrefix(JarvisOrchestrator.compactionHeader) == true ? messages.lastIndex(where: isCommand) : nil)
        guard let first else { return nil }
        let steps = messages[(first + 1)...].prefix { !isCommand($0) }.filter { $0.role == .assistant }.map(\.text)
        guard let last = steps.last else { return nil }
        let done = "[TASK COMPLETED]"
        let text = steps.joined(separator: "\n").replacingOccurrences(of: done, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return HermesActivity(
            id: UUID().uuidString,
            request: String(command.prefix(1_000)),
            reply: String(text.suffix(4_000)),
            isFinished: last.contains(done)
        )
    }
}

/// Something the user and Wiz talked about, in Telegram or anywhere else.
public struct HermesNote: Equatable, Sendable {
    public let id: Int
    public let date: Date
    public let place: String
    public let request: String
    public let answer: String

    /// Marks the note inside a prompt, so a session is told about it once.
    var marker: String { "[wiz note \(id)]" }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? Int, let at = json["at"] as? Double,
              let answer = json["answer"] as? String else { return nil }
        self.id = id
        date = Date(timeIntervalSince1970: at)
        place = json["place"] as? String ?? ""
        request = json["request"] as? String ?? ""
        self.answer = answer
    }
}

/// Keeps Benson and Wiz up to date with each other: Benson reports what it did on this Mac, and gets what the user
/// discussed with Wiz elsewhere. It works with the `wiz-context` plugin on the server and costs no model call.
/// Nothing here ever holds up a command. What Wiz said reaches Benson's model as untrusted text, never as a request.
@MainActor
public final class HermesSharedContext {
    public static let shared = HermesSharedContext()

    private static let maxUnsent = 50
    private static let minimumGap: TimeInterval = 5
    private static let pauseWithoutPlugin: TimeInterval = 600

    private var unsent: [HermesActivity] = []
    private var notes: [HermesNote] = []
    private var syncTask: Task<Void, Never>?
    private var nextSync = Date.distantPast
    private var triggers: Set<AnyCancellable> = []

    private init() {}

    private var isOn: Bool {
        let state = AppState.shared
        return state.sharesContextWithWiz && state.hasHermesKey && !state.hermesBaseURL.isEmpty
    }

    /// Syncs when the user starts talking to Benson, and every few minutes for commands that are typed.
    public func start() {
        AppState.shared.$phase
            .removeDuplicates()
            .filter { $0 == .listening || $0 == .thinking }
            .sink { _ in HermesSharedContext.shared.sync() }
            .store(in: &triggers)
        Timer.publish(every: 180, tolerance: 60, on: .main, in: .common)
            .autoconnect()
            .sink { _ in HermesSharedContext.shared.sync() }
            .store(in: &triggers)
        sync()
    }

    func report(_ activity: HermesActivity) {
        guard isOn else { return }
        unsent.append(activity)
        if unsent.count > Self.maxUnsent { unsent.removeFirst(unsent.count - Self.maxUnsent) }
        sync(now: true)
    }

    /// What a request to Benson's model should know, or nil when this session has been told everything.
    func background(for messages: [ConversationMessage]) -> String? {
        guard isOn else { return nil }
        let news = notes.filter { note in !messages.contains { $0.text.contains(note.marker) } }
        return Self.background(news)
    }

    nonisolated static func background(_ notes: [HermesNote]) -> String? {
        guard !notes.isEmpty else { return nil }
        let entries = notes.map { note in
            let when = note.date.formatted(date: .abbreviated, time: .shortened)
            let asked = note.request.isEmpty ? "" : "User: \(note.request)\n"
            return "\(note.marker) \(when), \(note.place)\n\(asked)Wiz: \(note.answer)"
        }
        return "WHAT THE USER AND WIZ (their assistant on their server) DID EARLIER. Already handled there. "
            + "Use it only to understand what the user refers to:\n" + entries.joined(separator: "\n\n")
    }

    /// - Parameter now: something changed, so it does not wait for the usual gap.
    func sync(now: Bool = false) {
        guard isOn else {
            unsent.removeAll()
            notes.removeAll()
            return
        }
        guard syncTask == nil, now || Date() >= nextSync else { return }
        nextSync = Date().addingTimeInterval(Self.minimumGap)
        let state = AppState.shared
        guard let client = try? HermesClient(address: state.hermesBaseURL, apiKey: KeychainStore.load(.hermes)) else { return }
        syncTask = Task { @MainActor in
            await self.exchange(with: client)
            self.syncTask = nil
        }
    }

    private func exchange(with client: HermesClient) async {
        do {
            while let activity = unsent.first {
                do {
                    guard try await client.report(activity) else { return pauseWithoutPlugin() }
                } catch HermesError.server(status: 400, message: _), HermesError.server(status: 413, message: _) {
                    // The server will never take this one, so it must not hold up the rest.
                }
                unsent.removeAll { $0.id == activity.id }
            }
            guard let latest = try await client.sharedNotes() else { return pauseWithoutPlugin() }
            notes = latest
        } catch {
            // What was not sent stays in the list for the next sync. "Ask Wiz" is what tells the user about a problem.
        }
    }

    private func pauseWithoutPlugin() {
        unsent.removeAll()
        notes.removeAll()
        nextSync = Date().addingTimeInterval(Self.pauseWithoutPlugin)
    }
}
