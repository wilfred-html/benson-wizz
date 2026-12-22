import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import XCTest
@testable import JarvisCore

/// Times smart waiting against the fixed waits on real apps (TextEdit, Finder, System Settings, a Safari page
/// load), without any model. It moves the pointer and types, so it is skipped unless `BENSON_SETTLE_IT=1`:
///
///     BENSON_SETTLE_IT=1 swift test --filter SettleMeasurementTests
///
/// Needs Accessibility and Screen Recording for the process running the tests. Opens a scratch text file
/// in TextEdit, a Finder window, System Settings and Safari, and closes or quits what it opened.
/// `BENSON_SETTLE_OUT` may name a JSON file for the rows. The rows for opening an app or a page time a
/// quiet-window wait that was measured and not adopted (Benson keeps the old wait there).
/// `BENSON_SETTLE_DEBUG=1` prints what the detector saw for each step.
@MainActor
final class SettleMeasurementTests: XCTestCase {

    struct Row: Codable {
        var scenario: String
        var op: String
        /// Old wait between steps (fixed pause) and before the next screenshot (fixed pause + old settle wait).
        var fixedStepMs: Int
        var oldBeforeShotMs: Int
        /// Smart waiting: before a following key or typing step, before a following pointer step, and before the
        /// next screenshot (all from the end of the step). For clicks and presses `smartEffectMs` is when it was
        /// known whether the step did anything.
        var smartEffectMs: Int?
        var smartBeforeKeysMs: Int
        var smartStepMs: Int
        var smartBeforeShotMs: Int
        var result: String
        var firstChangeMs: Int?
        var lastChangeMs: Int?
        /// The screen still changed after the old fixed pause ended (the next step would have acted too early).
        var oldActedEarly: Bool
        /// Something relevant changed within 600 ms after smart waiting moved on.
        var changedAfterSmart: Bool
    }

    private var rows: [Row] = []
    private var launched: [NSRunningApplication] = []

    // MARK: Accessibility helpers

    private func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = attr(el, kAXPositionAttribute), let s = attr(el, kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    /// First element under `root` whose title, description or value is `title` (and role in `roles` when given).
    private func find(_ root: AXUIElement, title: String, roles: Set<String> = [], depth: Int = 12) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 3000 {
            let (el, d) = queue.removeFirst()
            seen += 1
            AXUIElementSetMessagingTimeout(el, 0.3)
            let role = attr(el, kAXRoleAttribute) as? String ?? ""
            let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { attr(el, $0) as? String }
            if names.contains(title), roles.isEmpty || roles.contains(role), let f = frame(el), f.width > 0 { return el }
            guard d < depth, let kids = attr(el, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for k in kids.prefix(80) { queue.append((k, d + 1)) }
        }
        return nil
    }

    private func app(_ pid: pid_t) -> AXUIElement {
        let a = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(a, 0.5)
        return a
    }

    private func frontPID() -> pid_t { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }

    private func sleepMs(_ ms: Int) async { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }

    // MARK: One measured step

    /// Runs `action`, then smart waiting and (at the same time) the old wait for the same step: the fixed pause,
    /// then the old screen-settle wait before a screenshot (`oldSettleMaxMs`, or the navigation waits).
    private func measure(
        _ scenario: String,
        op: String,
        fixedStepMs: Int,
        oldSettleMaxMs: UInt64 = 280,
        navigation: Bool = false,
        pageLoad: Bool = false,
        actionPoint: CGPoint? = nil,
        _ action: () async -> Void
    ) async {
        let preHash = ScreenVisionEngine.shared.currentRingHash()
        let browser = op == "open_url"
        var mark = SettleDetector.shared.mark(actionPoint: actionPoint)
        await action()
        mark.actedAt = ProcessInfo.processInfo.systemUptime
        let actedAt = Date()
        let profile = SettleProfile.forOp(op) ?? .key
        let cursor = InputInjector.shared.currentMouseLocation()

        // The old path, from the same moment: fixed pause, then the settle wait the orchestrator did before the
        // next screenshot (for navigation: the settle wait, then the page-load settle wait).
        let oldTask = Task { @MainActor () -> Int in
            try? await Task.sleep(nanoseconds: UInt64(fixedStepMs) * 1_000_000)
            if navigation {
                await ScreenVisionEngine.shared.waitForScreenSettle(cursorGlobalPoint: cursor, preActionHash: preHash, idleSettleMs: op == "open_url" ? 240 : 160)
                let loaded = pageLoad ? await self.pollPageLoad(smart: false, since: 0) : nil
                await ScreenVisionEngine.shared.waitForScreenSettle(cursorGlobalPoint: cursor, initialDelayMs: loaded == true ? 60 : 180,
                                                                   maxWaitMs: loaded == true ? 900 : 2000, idleSettleMs: 240)
            } else {
                await ScreenVisionEngine.shared.waitForScreenSettle(cursorGlobalPoint: cursor, preActionHash: preHash, maxWaitMs: oldSettleMaxMs)
            }
            return Int(Date().timeIntervalSince(actedAt) * 1000)
        }
        let effect: SettleOutcome? = profile.judgesEffect ? await SettleDetector.shared.wait(after: mark, profile: .effect) : nil
        _ = await SettleDetector.shared.wait(after: mark, profile: .beforeKeys)
        let beforeKeysMs = Int(Date().timeIntervalSince(actedAt) * 1000)
        // As the orchestrator does: in a browser the page's load state is the gate, not a quiet screen.
        let smart = browser
            ? SettleOutcome(result: .settled, waitedMs: 0, sinceActionMs: 0, firstChangeMs: nil, accessibilityEvents: 0, pixelEvents: 0)
            : await SettleDetector.shared.wait(after: mark, profile: profile.withoutEffectCheck)
        var smartTotal = Int(Date().timeIntervalSince(actedAt) * 1000)
        if navigation {
            let loadStart = Date()
            let loaded = pageLoad ? await pollPageLoad(smart: true, since: mark.uptime) : nil
            smartTotal += Int(Date().timeIntervalSince(loadStart) * 1000)
            // Smart page-load settle: a fresh look that ends as soon as the page is quiet.
            let page = SettleDetector.shared.mark(trackMoving: false)
            let p = await SettleDetector.shared.wait(after: page, profile: SettleProfile(quietMs: 150, firstChangeMs: loaded == true ? 100 : 250, maxMs: loaded == true ? 700 : 2000))
            smartTotal += p.waitedMs
        }
        let settledAt = ProcessInfo.processInfo.systemUptime
        _ = await SettleDetector.shared.wait(after: mark, profile: .screenshot)
        let beforeShotMs = Int(Date().timeIntervalSince(actedAt) * 1000)
        let oldMs = await oldTask.value
        let late = await SettleDetector.shared.waitForChange(since: settledAt, timeoutMs: 600)
        if ProcessInfo.processInfo.environment["BENSON_SETTLE_DEBUG"] == "1" {
            print("SETTLEDEBUG \(scenario): " + SettleDetector.shared.debugSignals(after: mark).prefix(60).joined(separator: "; "))
        }
        let row = Row(
            scenario: scenario, op: op, fixedStepMs: fixedStepMs, oldBeforeShotMs: oldMs,
            smartEffectMs: effect.map { $0.waitedMs }, smartBeforeKeysMs: beforeKeysMs,
            smartStepMs: smartTotal, smartBeforeShotMs: max(smartTotal, beforeShotMs),
            result: (effect?.result ?? smart.result).rawValue, firstChangeMs: smart.firstChangeMs, lastChangeMs: smart.lastChangeMs,
            oldActedEarly: (smart.lastChangeMs ?? -1) > fixedStepMs, changedAfterSmart: late
        )
        rows.append(row)
        print(String(format: "SETTLE %-44@ %-10@ fixed %4d | effect %@ keys %4d still %4d (%@, first %@, last %@) | before shot old %4d smart %4d%@%@",
                     scenario as NSString, op as NSString, fixedStepMs, (effect.map { "\($0.waitedMs) \($0.result.rawValue)" } ?? "-") as NSString,
                     beforeKeysMs, smartTotal, smart.result.rawValue as NSString,
                     (smart.firstChangeMs.map(String.init) ?? "-") as NSString, (smart.lastChangeMs.map(String.init) ?? "-") as NSString,
                     oldMs, row.smartBeforeShotMs, row.oldActedEarly ? " old-early" : "", late ? " changed-after" : ""))
        await sleepMs(400)
    }

    /// The browser's load state, the way the orchestrator waits for it (old: read every 120 ms; smart: also ends
    /// on the page's own "loaded" notification and reads again when it arrives).
    private func pollPageLoad(smart: Bool, since: Double) async -> Bool? {
        let pid = frontPID()
        let start = Date()
        var loaded: Bool? = nil
        var unknownSince: Date? = nil
        if smart { SettleDetector.shared.observe(pid: pid) }
        while Date().timeIntervalSince(start) * 1000 < Double(PageLoadPolicy.maxWaitMs) {
            let state = await Task.detached { AccessibilityEngine.shared.webAreaLoadState(pid: pid) }.value
            loaded = state.flatMap { PageLoadPolicy.isLoaded(loaded: $0.loaded, progress: $0.progress) }
            if loaded == true { break }
            if smart && loaded == nil && SettleDetector.shared.sawPageLoad(since: since, pid: pid) { loaded = true; break }
            if loaded == nil {
                if unknownSince == nil { unknownSince = Date() }
                if let u = unknownSince, Date().timeIntervalSince(u) > 1.0 { break }
            } else {
                unknownSince = nil
            }
            if smart {
                let checkedAt = ProcessInfo.processInfo.systemUptime
                _ = await SettleDetector.shared.waitForPageLoadNotice(since: checkedAt, pid: pid, timeoutMs: 120)
            } else {
                await sleepMs(120)
            }
        }
        return loaded
    }

    private func launch(bundleID: String, open urls: [URL] = []) async -> NSRunningApplication? {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let result: NSRunningApplication? = await withCheckedContinuation { c in
            if urls.isEmpty {
                NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, _ in c.resume(returning: app) }
            } else {
                NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config) { app, _ in c.resume(returning: app) }
            }
        }
        if running == nil, let result { launched.append(result) }
        return result
    }

    private func waitFront(_ bundleID: String, timeoutMs: Int = 6000) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) * 1000 < Double(timeoutMs) {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID { return true }
            await sleepMs(50)
        }
        return false
    }

    private func center(_ el: AXUIElement?) -> CGPoint? {
        guard let el, let f = frame(el) else { return nil }
        return CGPoint(x: f.midX, y: f.midY)
    }

    // MARK: The run

    func testMeasureSmartWaitingAgainstFixedWaits() async throws {
        guard ProcessInfo.processInfo.environment["BENSON_SETTLE_IT"] == "1" else {
            throw XCTSkip("Set BENSON_SETTLE_IT=1 to drive real apps.")
        }
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
            throw XCTSkip("Needs Accessibility and Screen Recording.")
        }
        ScreenVisionEngine.shared.startLiveBuffer(privacyShieldEnabled: false, excludedAppNames: [])
        SettleDetector.shared.start()
        for _ in 0..<60 where !ScreenVisionEngine.shared.liveStreamStatus().running { await sleepMs(100) }
        XCTAssertTrue(ScreenVisionEngine.shared.liveStreamStatus().running, "live stream did not start")
        await ScreenVisionEngine.shared.setActingHighFPS(true, awaitApply: true)
        await sleepMs(800)
        defer {
            ScreenVisionEngine.shared.setActingHighFPS(false)
        }

        try await textEdit()
        await finder()
        await systemSettings()
        await safari()

        for app in launched { app.terminate() }

        if let out = ProcessInfo.processInfo.environment["BENSON_SETTLE_OUT"] {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(rows).write(to: URL(fileURLWithPath: out))
        }
        XCTAssertFalse(rows.isEmpty)
    }

    private func textEdit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("benson-settle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("Settle test.txt")
        try "".write(to: file, atomically: true, encoding: .utf8)
        await measure("TextEdit: open a document", op: "open_app", fixedStepMs: 0, navigation: true) {
            _ = await self.launch(bundleID: "com.apple.TextEdit", open: [file])
            _ = await self.waitFront("com.apple.TextEdit")
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.TextEdit" else { return }
        let pid = frontPID()
        await measure("TextEdit: type a line", op: "type_text", fixedStepMs: 20) {
            InputInjector.shared.typeText("Smart waiting test line")
        }
        await measure("TextEdit: select all", op: "hotkey", fixedStepMs: 65) {
            _ = InputInjector.shared.pressHotkey(["cmd", "a"])
        }
        await measure("TextEdit: Return key", op: "key", fixedStepMs: 20) {
            _ = InputInjector.shared.pressKey("right")
            _ = InputInjector.shared.pressKey("return")
        }
        if let menuBar = attr(app(pid), kAXMenuBarAttribute).map({ $0 as! AXUIElement }),
           let format = center(find(menuBar, title: "Format", roles: ["AXMenuBarItem"], depth: 1)) {
            await measure("TextEdit: click the Format menu", op: "click", fixedStepMs: 90, actionPoint: format) {
                InputInjector.shared.click(at: format)
            }
            await measure("TextEdit: Escape closes the menu", op: "key", fixedStepMs: 20) {
                _ = InputInjector.shared.pressKey("escape")
            }
        }
        if let win = attr(app(pid), kAXFocusedWindowAttribute).map({ $0 as! AXUIElement }), let f = frame(win) {
            // The empty middle of the title bar: a click that changes nothing.
            await sleepMs(1200)
            let p = CGPoint(x: f.midX + f.width * 0.25, y: f.minY + 12)
            await measure("TextEdit: click an empty title bar", op: "click", fixedStepMs: 90, actionPoint: p) {
                InputInjector.shared.click(at: p)
            }
            // Into the text: moves the caret, little else.
            let t = CGPoint(x: f.minX + 120, y: f.minY + 120)
            await measure("TextEdit: click into the text", op: "click", fixedStepMs: 90, actionPoint: t) {
                InputInjector.shared.click(at: t)
            }
        }
        await measure("TextEdit: undo typing", op: "hotkey", fixedStepMs: 65) {
            _ = InputInjector.shared.pressHotkey(["cmd", "z"])
        }
    }

    private func finder() async {
        await measure("Finder: new window", op: "hotkey", fixedStepMs: 65) {
            _ = await self.launch(bundleID: "com.apple.finder")
            _ = await self.waitFront("com.apple.finder")
            _ = InputInjector.shared.pressHotkey(["cmd", "n"])
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" else { return }
        let pid = frontPID()
        await sleepMs(300)
        guard let win = attr(app(pid), kAXFocusedWindowAttribute).map({ $0 as! AXUIElement }) else { return }
        for name in ["Applications", "Downloads", "Documents"] {
            guard let p = center(find(win, title: name, roles: ["AXStaticText", "AXRow", "AXCell"])) else { continue }
            await measure("Finder: click \(name) in the sidebar", op: "click", fixedStepMs: 90, actionPoint: p) {
                InputInjector.shared.click(at: p)
            }
        }
        await measure("Finder: close the window", op: "hotkey", fixedStepMs: 65) {
            _ = InputInjector.shared.pressHotkey(["cmd", "w"])
        }
    }

    private func systemSettings() async {
        await measure("System Settings: open", op: "open_app", fixedStepMs: 0, navigation: true) {
            _ = await self.launch(bundleID: "com.apple.systempreferences")
            _ = await self.waitFront("com.apple.systempreferences")
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences" else { return }
        let pid = frontPID()
        await sleepMs(600)
        guard let win = attr(app(pid), kAXFocusedWindowAttribute).map({ $0 as! AXUIElement }) else { return }
        for name in ["Appearance", "Bluetooth", "General"] {
            guard let el = find(win, title: name) else { continue }
            let p = center(el)!
            await measure("System Settings: click \(name)", op: "click", fixedStepMs: 90, actionPoint: p) {
                InputInjector.shared.click(at: p)
            }
        }
        if let el = find(win, title: "Wi-Fi") {
            await measure("System Settings: press Wi-Fi (accessibility)", op: "press", fixedStepMs: 20) {
                InputClock.noteInput()
                _ = AXUIElementPerformAction(el, kAXPressAction as CFString)
            }
        }
        if let f = frame(win) {
            // Empty toolbar space at the top right: changes nothing. Let the pane finish loading first.
            await sleepMs(1200)
            let p = CGPoint(x: f.maxX - 60, y: f.minY + 26)
            await measure("System Settings: click blank space", op: "click", fixedStepMs: 90, actionPoint: p) {
                InputInjector.shared.click(at: p)
            }
        }
    }

    private func safari() async {
        guard let url = URL(string: "https://example.com/") else { return }
        await measure("Safari: open example.com", op: "open_url", fixedStepMs: 0, navigation: true, pageLoad: true) {
            _ = await self.launch(bundleID: "com.apple.Safari", open: [url])
            _ = await self.waitFront("com.apple.Safari")
        }
        guard let wiki = URL(string: "https://en.wikipedia.org/wiki/Main_Page") else { return }
        await measure("Safari: open a Wikipedia page", op: "open_url", fixedStepMs: 0, navigation: true, pageLoad: true) {
            _ = await self.launch(bundleID: "com.apple.Safari", open: [wiki])
        }
    }
}
