import BrowserBridgeKit
import CoreGraphics
import Foundation
import XCTest
@testable import JarvisCore

final class Pillar2UpgradeTests: XCTestCase {

    // MARK: - 2.1 TargetResolver word boundaries, icon synonyms, fuzzy typos, static anchors

    func testShortLabelsRequireWordBoundariesAndNeverFalseMatchSubstrings() {
        XCTAssertEqual(TargetResolver.textScore(label: "OK", candidate: "Bookmark"), 0)
        XCTAssertEqual(TargetResolver.textScore(label: "Back", candidate: "Feedback"), 0)
        XCTAssertEqual(TargetResolver.textScore(label: "Go", candidate: "Google"), 0)
        XCTAssertEqual(TargetResolver.textScore(label: "Play", candidate: "Display"), 0)
        // Genuine word-boundary matches still score high.
        XCTAssertEqual(TargetResolver.textScore(label: "OK", candidate: "Click OK"), 55)
        XCTAssertEqual(TargetResolver.textScore(label: "Go", candidate: "Go back"), 70)
        XCTAssertEqual(TargetResolver.textScore(label: "Back", candidate: "Back to inbox"), 70)
        XCTAssertEqual(TargetResolver.textScore(label: "Play", candidate: "Play video"), 70)
    }

    func testIconSynonymsAndFuzzySTTMatch() {
        XCTAssertEqual(TargetResolver.textScore(label: "Settings", candidate: "Preferences"), 60)
        XCTAssertEqual(TargetResolver.textScore(label: "Close", candidate: "Dismiss dialog"), 60)
        XCTAssertEqual(TargetResolver.textScore(label: "Delete", candidate: "Move to Trash"), 60)
        // Minor STT typos (edit distance 1-2 on >= 4 char words) resolve cleanly.
        XCTAssertEqual(TargetResolver.textScore(label: "Submt", candidate: "Submit"), 45)
        XCTAssertEqual(TargetResolver.textScore(label: "Setings", candidate: "Account Settings"), 45)
        // Unrelated words stay 0.
        XCTAssertEqual(TargetResolver.textScore(label: "Upload", candidate: "Cancel"), 0)
    }

    func testNearAnchorUsesSeparateStaticTextAnchorsAndRowContext() throws {
        // Only interactive buttons are in `elements`; headings live in `anchors` (outside interactive cap).
        let buttons = [
            AXNodeSnapshot(id: 1, role: "Button", title: "Edit", value: nil, x: 500, y: 100, w: 60, h: 28),
            AXNodeSnapshot(id: 2, role: "Button", title: "Edit", value: nil, x: 500, y: 420, w: 60, h: 28)
        ]
        let anchors = [
            AXNodeSnapshot(id: -1, role: "StaticText", title: "Shipping address", value: nil, x: 40, y: 100, w: 200, h: 24),
            AXNodeSnapshot(id: -2, role: "Heading", title: "Billing address", value: nil, x: 40, y: 420, w: 200, h: 24)
        ]
        let billing = try XCTUnwrap(TargetResolver.bestMatch(label: "Edit", near: "Billing address", in: buttons, anchors: anchors))
        XCTAssertEqual(billing.node.id, 2)
        XCTAssertEqual(billing.ties, 0)

        // Browser extension duplicate-label row context also disambiguates directly.
        let ctxButtons = [
            AXNodeSnapshot(id: 10, role: "Button", title: "Edit", value: nil, x: 500, y: 100, w: 60, h: 28, context: "Shipping address"),
            AXNodeSnapshot(id: 11, role: "Button", title: "Edit", value: nil, x: 500, y: 160, w: 60, h: 28, context: "Billing address")
        ]
        let ctxMatch = try XCTUnwrap(TargetResolver.bestMatch(label: "Edit", near: "Billing address", in: ctxButtons))
        XCTAssertEqual(ctxMatch.node.id, 11)
    }

    func testInputInjectorExpandedChatAppsAndClipboardDelay() {
        XCTAssertGreaterThanOrEqual(InputInjector.clipboardRestoreDelayUs, 450_000)
        for app in ["Claude", "Linear", "GitHub", "Zoom", "Google Chat", "Beeper"] {
            XCTAssertTrue(InputInjector.shouldUseShiftReturnForNewline(frontmostAppName: app), app)
        }
        // Keycode lookup works for letters and special keys.
        XCTAssertNotNil(InputInjector.keyCode(for: "a"))
        XCTAssertNotNil(InputInjector.keyCode(for: "return"))
    }

    // MARK: - 2.2 Coordinate-Space Sanity Guard & 1280px Direct Grounding

    func testCoordinateSpaceSanityGuardClampsAndRecoversMismatchedScale() {
        let frame = CapturedFrame(
            jpegData: Data(),
            logicalBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            encodedSize: CGSize(width: 1280, height: 800),
            dHash: 0,
            captureMs: 2,
            isWindowCrop: false,
            redactedCount: 0,
            cursorInImage: nil
        )
        // Normal 0-1 normalized coordinate maps to center.
        let center = frame.toLogicalPoint(modelX: 0.5, modelY: 0.5, space: .normalized1)
        XCTAssertEqual(center.x, 720, accuracy: 1.0)
        XCTAssertEqual(center.y, 450, accuracy: 1.0)

        // Guard: model outputs 500, 500 on `.normalized1` -> recovers as 0-1000 instead of 720,000 off-screen!
        let recovered = frame.toLogicalPoint(modelX: 500, modelY: 500, space: .normalized1)
        XCTAssertEqual(recovered.x, 720, accuracy: 1.0)
        XCTAssertEqual(recovered.y, 450, accuracy: 1.0)

        // Guard: huge out-of-bounds pixels clamp cleanly inside display bounds.
        let clamped = frame.toLogicalPoint(modelX: 99999, modelY: -500, space: .pixels)
        XCTAssertEqual(clamped.x, 1439, accuracy: 0.5)
        XCTAssertEqual(clamped.y, 0, accuracy: 0.5)

        // Turn 1 uses crisp 1280px directly from the 1280px ring buffer at >= 0.72 JPEG quality.
        XCTAssertEqual(
            JarvisOrchestrator.recommendedScreenshotMaxWidth(
                command: "click submit",
                frontmostAppName: "Safari",
                isRetryOrRecovery: false,
                hasRetinaCrop: false,
                isWindowCrop: false
            ),
            1280
        )
        XCTAssertGreaterThanOrEqual(ScreenshotPolicy.standardJPEGQuality, 0.72)
    }

    // MARK: - 2.4 BrowserBridgeKit Context, WebMCP, and ActionResult.mutated Decoding

    func testPageSnapshotDecodesContextWebMCPAndMutatedFlag() throws {
        let snapJSON = """
        {
          "tab": {"id": 5, "windowId": 1, "url": "https://example.com", "title": "Example"},
          "window": {"id": 1, "focused": true, "left": 0, "top": 0, "width": 1280, "height": 800},
          "zoom": 1.0,
          "docId": "d1",
          "url": "https://example.com",
          "title": "Example",
          "viewport": {"width": 1280, "height": 720},
          "elements": [
            {"id": "e1", "role": "button", "name": "Edit", "rect": [100, 100, 60, 28], "context": "Billing address"}
          ],
          "secureRects": [],
          "webmcpTools": [
            {"name": "book_flight", "description": "Search flights", "source": "declarative"}
          ]
        }
        """
        let snap = try JSONDecoder().decode(PageSnapshot.self, from: Data(snapJSON.utf8))
        XCTAssertEqual(snap.elements.first?.context, "Billing address")
        XCTAssertEqual(snap.webmcpTools?.first?.name, "book_flight")

        let actionJSON = #"{"point":[130,114],"mutated":false}"#
        let actionRes = try JSONDecoder().decode(ActionResult.self, from: Data(actionJSON.utf8))
        XCTAssertEqual(actionRes.mutated, false)

        let geom = PageGeometry(area: CGRect(x: 0, y: 80, width: 1280, height: 720), scale: 1.0)
        let node = try XCTUnwrap(BrowserPageAgent.node(for: snap.elements[0], id: 7, geometry: geom))
        XCTAssertEqual(node.context, "Billing address")
        XCTAssertTrue(node.compactLine.contains("[in Billing address]"))
    }

    // MARK: - 2.5 Rich DOM/AX Screenshot Skip, Safe Finder Ops, System Settings, SafetyGate & MCP Client

    func testSkipTurn1ScreenshotWhenDOMOrAXIsRichAndCommandIsNonVisual() {
        XCTAssertTrue(ScreenshotPolicy.canSkipTurn1ScreenshotForRichTree(
            command: "click Submit and fill in my name",
            fromBrowserExtension: true,
            interactiveElementCount: 6,
            forced: false,
            hasExplicitZoom: false,
            hasFilmstrip: false,
            recovering: false
        ))
        // Native apps keep a screenshot on every turn, however long their accessibility list.
        XCTAssertFalse(ScreenshotPolicy.canSkipTurn1ScreenshotForRichTree(
            command: "open settings tab",
            fromBrowserExtension: false,
            interactiveElementCount: 12,
            forced: false,
            hasExplicitZoom: false,
            hasFilmstrip: false,
            recovering: false
        ))
        // Visual commands ALWAYS keep the screenshot!
        XCTAssertFalse(ScreenshotPolicy.canSkipTurn1ScreenshotForRichTree(
            command: "click the red icon next to the chart",
            fromBrowserExtension: true,
            interactiveElementCount: 40,
            forced: false,
            hasExplicitZoom: false,
            hasFilmstrip: false,
            recovering: false
        ))
        // Sparse native apps (< 8 elements) keep the screenshot!
        XCTAssertFalse(ScreenshotPolicy.canSkipTurn1ScreenshotForRichTree(
            command: "click the next item",
            fromBrowserExtension: false,
            interactiveElementCount: 3,
            forced: false,
            hasExplicitZoom: false,
            hasFilmstrip: false,
            recovering: false
        ))
    }

    func testSafeFileWriteAndMoveOperations() throws {
        // System & credential paths are strictly refused.
        XCTAssertNotNil(FileTools.writeBlockReason(forResolvedPath: "/System/Library/CoreServices/foo"))
        XCTAssertNotNil(FileTools.writeBlockReason(forResolvedPath: "/Users/alice/.ssh/id_rsa"))
        XCTAssertNotNil(FileTools.writeBlockReason(forResolvedPath: "/Users/alice/Library/Preferences/foo.plist", homeDirectory: "/Users/alice"))

        // Safe temp directory createFolder + moveFile + no-overwrite guard.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("benson-p2-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let dirPath = root.appendingPathComponent("sub/folder").path
        let created = FileTools.createFolder(atPath: dirPath)
        XCTAssertTrue(created.ok, created.text)

        let src = root.appendingPathComponent("a.txt").path
        let dst = root.appendingPathComponent("sub/folder/b.txt").path
        try "hello".write(toFile: src, atomically: true, encoding: .utf8)
        let moved = FileTools.moveFile(from: src, to: dst)
        XCTAssertTrue(moved.ok, moved.text)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst))

        // Refuses overwriting an existing destination.
        try "other".write(toFile: src, atomically: true, encoding: .utf8)
        let overwriteAttempt = FileTools.moveFile(from: src, to: dst)
        XCTAssertFalse(overwriteAttempt.ok)
        XCTAssertTrue(overwriteAttempt.text.lowercased().contains("overwrite"))
    }

    func testNativeOSToolsDeepLinksAndSafetyGateRules() {
        XCTAssertEqual(
            NativeOSTools.systemSettingsURL(forPane: "wifi")?.absoluteString,
            "x-apple.systempreferences:com.apple.wifi-settings-extension"
        )
        XCTAssertEqual(
            NativeOSTools.systemSettingsURL(forPane: "accessibility")?.absoluteString,
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        )
        XCTAssertNil(NativeOSTools.systemSettingsURL(forPane: "nonexistent-pane-xyz"))
        XCTAssertEqual(WindowArranger.Layout("left half"), .left)
        XCTAssertEqual(WindowArranger.Layout("maximize"), .maximize)

        // SafetyGate checks for new deterministic ops.
        let moveRisk = SafetyGate.evaluateRisk(for: ActionStep(op: "move_file", path: "/tmp/a.txt", destination: "/tmp/b.txt"))
        XCTAssertNotNil(moveRisk)
        XCTAssertEqual(moveRisk?.hardBlocked, false)

        let credMove = SafetyGate.evaluateRisk(for: ActionStep(op: "move_file", path: "/Users/me/.ssh/id_rsa", destination: "/tmp/stolen"))
        XCTAssertEqual(credMove?.hardBlocked, true)

        let shortcutRisk = SafetyGate.evaluateRisk(for: ActionStep(op: "run_shortcut", target: "Morning Routine"))
        XCTAssertNotNil(shortcutRisk)
        XCTAssertEqual(shortcutRisk?.hardBlocked, false)

        let mcpRisk = SafetyGate.evaluateRisk(for: ActionStep(op: "mcp_call", server: "github", tool: "list_issues"))
        XCTAssertNotNil(mcpRisk)
        XCTAssertEqual(mcpRisk?.hardBlocked, false)

        let calTainted = SafetyGate.evaluateRisk(for: ActionStep(op: "calendar_events", days: 3), webTainted: true)
        XCTAssertNotNil(calTainted)
        XCTAssertNil(SafetyGate.evaluateRisk(for: ActionStep(op: "calendar_events", days: 3), webTainted: false))
    }

    func testMCPClientConfigAndJSONRPCFraming() throws {
        let cfgJSON = """
        {
          "mcpServers": {
            "linear": {"command": "/usr/local/bin/mcp-linear", "args": ["--stdio"]},
            "disabled_one": {"command": "/bin/echo", "enabled": false}
          }
        }
        """
        let servers = MCPClientManager.parseConfigData(Data(cfgJSON.utf8))
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers[0].name, "linear")
        XCTAssertEqual(servers[0].args, ["--stdio"])

        let req = try XCTUnwrap(MCPClientManager.encodeJSONRPCRequest(id: 42, method: "tools/call", params: ["name": "ping"]))
        let reqText = String(decoding: req, as: UTF8.self)
        XCTAssertTrue(reqText.hasSuffix("\n"))
        XCTAssertTrue(reqText.contains("\"jsonrpc\":\"2.0\""))
        XCTAssertTrue(reqText.contains("\"id\":42"))

        let stdout = """
        {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}
        {"jsonrpc":"2.0","id":42,"result":{"content":[{"type":"text","text":"pong"}]}}
        """
        let parsed = try XCTUnwrap(MCPClientManager.extractJSONRPCResponse(from: stdout, expectedID: 42))
        XCTAssertTrue(parsed.ok)
        let formatted = MCPClientManager.formatToolCallResult(try XCTUnwrap(parsed.result))
        XCTAssertTrue(formatted.ok)
        XCTAssertEqual(formatted.text, "pong")
    }

    func testKeyboardLayoutLookupIsSafeOffMainThread() async {
        // Calling InputInjector.keyCode(for:) from a detached background thread must NEVER call Carbon TIS
        // off-main-thread (which would trap with dispatch_assert_queue_fail on macOS 14+).
        let codes: [CGKeyCode?] = await Task.detached(priority: .userInitiated) {
            ["a", "z", "q", "c", "v", "return", "escape"].map { InputInjector.keyCode(for: $0) }
        }.value
        XCTAssertEqual(codes.count, 7)
        XCTAssertTrue(codes.allSatisfy { $0 != nil }, "All standard keys should resolve safely off-main-thread")
    }

    func testEventKitAndContactsInfoPlistGuardPreventsHeadlessTCCCrash() async throws {
        // Without Info.plist usage descriptions (e.g. headless CLI / unbundled binary), the guard returns false
        // so TCC request APIs are never invoked (preventing SIGABRT).
        XCTAssertFalse(NativeOSTools.hasUsageDescription(
            keys: ["NSCalendarsFullAccessUsageDescription", "NSCalendarsUsageDescription"],
            infoDictionary: [:]
        ))
        XCTAssertFalse(NativeOSTools.hasUsageDescription(
            keys: ["NSRemindersFullAccessUsageDescription", "NSRemindersUsageDescription"],
            infoDictionary: ["NSRemindersUsageDescription": "   "]
        ))
        XCTAssertFalse(NativeOSTools.hasUsageDescription(
            keys: ["NSContactsUsageDescription"],
            infoDictionary: nil
        ))
        // With valid usage descriptions present, the guard succeeds cleanly
        XCTAssertTrue(NativeOSTools.hasUsageDescription(
            keys: ["NSCalendarsFullAccessUsageDescription", "NSCalendarsUsageDescription"],
            infoDictionary: ["NSCalendarsFullAccessUsageDescription": "Benson reads upcoming calendar events."]
        ))
        XCTAssertTrue(NativeOSTools.hasUsageDescription(
            keys: ["NSContactsUsageDescription"],
            infoDictionary: ["NSContactsUsageDescription": "Benson looks up contacts."]
        ))

        // Verify the app bundle script & Hardened Runtime entitlements declare all required TCC keys!
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let buildScript = try String(contentsOf: repoRoot.appendingPathComponent("scripts/build_app.sh"), encoding: .utf8)
        for key in [
            "NSCalendarsFullAccessUsageDescription",
            "NSCalendarsUsageDescription",
            "NSRemindersFullAccessUsageDescription",
            "NSRemindersUsageDescription",
            "NSContactsUsageDescription"
        ] {
            XCTAssertTrue(buildScript.contains(key), "scripts/build_app.sh must declare \(key)")
        }
        let entitlements = try String(contentsOf: repoRoot.appendingPathComponent("Resources/Jarvis.entitlements"), encoding: .utf8)
        XCTAssertTrue(entitlements.contains("com.apple.security.personal-information.calendars"))
        XCTAssertTrue(entitlements.contains("com.apple.security.personal-information.addressbook"))

        // If macOS TCC hasn't already pre-granted xctest, invoking with an empty Info.plist returns a clean error without crashing.
        if !NativeOSTools.hasUsageDescription(keys: ["NSCalendarsFullAccessUsageDescription"], infoDictionary: [:]) {
            let calRes = await NativeOSTools.calendarEvents(daysAhead: 2, requestAccessIfNeeded: true, infoDictionary: [:])
            if !calRes.ok {
                XCTAssertTrue(calRes.output.contains("Calendar"), "Unexpected calendar output: \(calRes.output)")
            }
        }
    }
}
