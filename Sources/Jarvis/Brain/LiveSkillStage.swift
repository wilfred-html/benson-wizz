import AppKit
import Foundation

/// The real screen, for `SkillRunner`: finds things through accessibility (or Benson's browser extension) and does each
/// step through `JarvisOrchestrator.executeBatch`, so SafetyGate and the confirm card apply as they do to any command.
@MainActor
final class LiveSkillStage: SkillStage {
    private let orchestrator: JarvisOrchestrator
    private let taskID: UUID
    /// When the screen was last looked at: changes since then are worth another look.
    private var lookedAt = ProcessInfo.processInfo.systemUptime

    init(orchestrator: JarvisOrchestrator, taskID: UUID) {
        self.orchestrator = orchestrator
        self.taskID = taskID
        SettleDetector.shared.start()
    }

    private var front: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

    func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
    func frontApp() -> String { front?.localizedName ?? "" }
    func interruption() -> SkillInterruption? { orchestrator.skillInterruption(taskID: taskID) }
    func waitForResume() async -> Bool { await orchestrator.skillWaitForResume(taskID: taskID) }
    func waitForPrivateTyping() async -> Bool { await orchestrator.skillWaitForPrivateTyping(taskID: taskID) }

    func find(_ target: SkillTarget) async -> SkillSighting {
        lookedAt = uptime()
        let snap = await orchestrator.skillSnapshot()
        let seen = SkillTargetFinder.find(target, in: snap.elements, anchors: snap.staticAnchors)
        // Apps that draw their own buttons name nothing: read the screen, for steps that were found that way before.
        if case .missing = seen, target.role == "text", let label = target.label,
           let text = await orchestrator.skillTextOnScreen(label), SkillTargetFinder.plain(text) == SkillTargetFinder.plain(label) {
            return .onScreen(text)
        }
        return seen
    }

    func waitForChange(upToMs: Int) async -> Bool {
        let changed = await SettleDetector.shared.waitForChange(since: lookedAt, timeoutMs: upToMs)
        lookedAt = uptime()
        return changed
    }

    func settle(before op: String) async { await orchestrator.skillSettle(before: op) }

    func hasWindow(_ app: String) async -> Bool {
        lookedAt = uptime()
        guard let front, front.localizedName?.caseInsensitiveCompare(app) == .orderedSame
            || (SafetyGate.isBrowserApp(app) && SafetyGate.isBrowserApp(front.localizedName ?? "")) else { return false }
        return await orchestrator.skillHasWindow(pid: front.processIdentifier)
    }

    func pageHost() async -> String? {
        lookedAt = uptime()
        guard let front, SafetyGate.isBrowserApp(front.localizedName ?? "") else { return nil }
        return await SensitiveSiteGuard.frontTabAddress(pid: front.processIdentifier).host
    }

    func pageLoaded() async -> Bool? {
        guard let front, SafetyGate.isBrowserApp(front.localizedName ?? "") else { return nil }
        let pid = front.processIdentifier
        return await Task.detached(priority: .high) {
            AccessibilityEngine.shared.webAreaLoadState(pid: pid)
        }.value.flatMap { PageLoadPolicy.isLoaded(loaded: $0.loaded, progress: $0.progress) }
    }

    func hasTextFocus() async -> Bool {
        lookedAt = uptime()
        return await Task.detached(priority: .high) { AccessibilityEngine.shared.isFocusedElementTextInput() }.value
    }

    func isVisible(_ text: String) async -> Bool {
        lookedAt = uptime()
        return await orchestrator.skillSees(text, taskID: taskID)
    }

    func allowSite(_ host: String) { orchestrator.skillAllowSite(host) }
    func perform(_ action: ActionStep) async -> SkillOutcome { await orchestrator.skillPerform(action, taskID: taskID) }
    func say(_ command: String) async -> SkillOutcome { await orchestrator.skillSay(command, taskID: taskID) }
}
