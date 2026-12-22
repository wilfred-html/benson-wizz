import BrowserBridgeKit
import Darwin
import Foundation
import XCTest
@testable import JarvisCore

/// The whole path with a real browser: the unpacked extension, the real native host binary and Benson's
/// bridge, on a local test page (browser-extension/test/e2e/pages). Opt-in, because it starts a browser:
///
///     BENSON_BROWSER_E2E=1 swift test --filter BrowserExtensionE2ETests
///
/// Google Chrome by default (BENSON_E2E_BROWSER picks another binary; BENSON_E2E_HOST the host, such as
/// build/Benson.app/Contents/Helpers/benson-browser-host). The browser runs headless in a
/// temporary profile, so it never touches the user's own profile or windows. The extension is loaded
/// over the DevTools pipe (`Extensions.loadUnpacked`), which branded Chrome allows for automation.
final class BrowserExtensionE2ETests: XCTestCase {
    static let defaultBrowser = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

    func testExtensionEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["BENSON_BROWSER_E2E"] == "1" else {
            throw XCTSkip("Set BENSON_BROWSER_E2E=1 to run against a real browser.")
        }
        let browserPath = env["BENSON_E2E_BROWSER"] ?? Self.defaultBrowser
        guard FileManager.default.isExecutableFile(atPath: browserPath) else {
            throw XCTSkip("No browser at \(browserPath)")
        }
        let root = BrowserBridgeTests.repoRoot
        let work = try BrowserBridgeTests.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: work) }

        // The host manifest goes in the temporary profile, exactly as Benson writes it.
        let profile = work.appendingPathComponent("profile", isDirectory: true)
        let hosts = profile.appendingPathComponent("NativeMessagingHosts", isDirectory: true)
        try FileManager.default.createDirectory(at: hosts, withIntermediateDirectories: true)
        // BENSON_E2E_HOST runs the signed host from a built app instead of the test build's. The browser
        // starts the host as a process of its own, which macOS asks before it opens files in Desktop or
        // Documents: a host in a checkout there would wait on that question and never connect. A copy in
        // the temporary folder needs no permission.
        let hostSource = env["BENSON_E2E_HOST"] ?? BrowserBridgeTests.hostBinary.path
        let hostPath = work.appendingPathComponent("benson-browser-host").path
        try FileManager.default.copyItem(atPath: hostSource, toPath: hostPath)
        try NativeHostInstaller.manifestData(hostPath: hostPath)
            .write(to: hosts.appendingPathComponent(NativeHostInstaller.manifestFileName))

        let web = try TestWebServer(root: root.appendingPathComponent("browser-extension/test/e2e/pages"))
        defer { web.stop() }
        let socketPath = work.appendingPathComponent("b.sock").path
        // The shared bridge, so the page agent (what AccessibilityEngine calls) is tested as well.
        let bridge = BrowserBridge.shared
        bridge.start(socketPath: socketPath, installHostManifests: false)
        defer { bridge.stop() }

        let page = "http://127.0.0.1:\(web.port)/index.html"
        let browser = try BrowserProcess(
            path: browserPath,
            arguments: [
                "--user-data-dir=\(profile.path)",
                "--remote-debugging-pipe",
                "--enable-unsafe-extension-debugging",
                "--headless=new",
                "--no-first-run",
                "--no-default-browser-check",
                "--use-mock-keychain",
                "--disable-sync",
                "--window-size=1200,900",
                page
            ],
            environment: [BridgeSocket.pathEnvironmentKey: socketPath],
            logFile: work.appendingPathComponent("browser.log").path
        )
        defer { browser.terminate() }

        let loaded = try browser.cdp("Extensions.loadUnpacked", ["path": root.appendingPathComponent("browser-extension/extension").path])
        XCTAssertEqual((loaded["result"] as? [String: Any])?["id"] as? String, BrowserBridgeProtocol.developmentExtensionID)

        let connection: BrowserConnection
        do {
            connection = try await BrowserBridgeTests.waitForConnection(bridge, timeout: 20)
        } catch {
            let log = (try? String(contentsOfFile: work.appendingPathComponent("browser.log").path, encoding: .utf8)) ?? ""
            let lines = log.split(separator: "\n").filter { $0.localizedCaseInsensitiveContains("native") || $0.localizedCaseInsensitiveContains("benson") }
            XCTFail("The extension never connected. Browser log: \(lines.suffix(8).joined(separator: "\n"))")
            throw error
        }
        XCTAssertEqual(connection.hello?.extension.id, BrowserBridgeProtocol.developmentExtensionID)
        XCTAssertEqual(connection.hello?.protocol, 1)

        // The extension can connect before the first tab has reached the test page.
        var state = try await connection.request(.state, TabParams(), as: StateResult.self, timeout: 5)
        for _ in 0..<50 where !state.tab.url.hasPrefix(page) {
            try await Task.sleep(nanoseconds: 100_000_000)
            state = try await connection.request(.state, TabParams(), as: StateResult.self, timeout: 5)
        }
        XCTAssertEqual(state.page, "ok")
        XCTAssertTrue(state.tab.url.hasPrefix(page), state.tab.url)

        func snapshot() async throws -> PageSnapshot {
            try await connection.request(.snapshot, SnapshotParams(maxElements: 150), as: PageSnapshot.self, timeout: 5)
        }
        func element(_ snap: PageSnapshot, _ name: String) throws -> PageElement {
            try XCTUnwrap(snap.elements.first { $0.name == name }, "no element named \(name): \(snap.elements.map(\.name))")
        }
        func act(_ method: BridgeMethod, _ name: String, in snap: PageSnapshot, _ set: (inout ElementParams) -> Void = { _ in }) async throws -> ActionResult {
            var params = ElementParams(tabId: snap.tab.id, id: try element(snap, name).id, docId: snap.docId)
            set(&params)
            return try await connection.request(method, params, as: ActionResult.self, timeout: 5)
        }
        func inspect(_ name: String, in snap: PageSnapshot) async throws -> InspectResult {
            let params = ElementParams(tabId: snap.tab.id, id: try element(snap, name).id, docId: snap.docId)
            return try await connection.request(.inspect, params, as: InspectResult.self, timeout: 5)
        }
        func pageText() async throws -> String {
            let result = try await connection.request(.readText, ReadTextParams(maxChars: 4000), as: TextResult.self, timeout: 5)
            return result.text
        }
        func expectError(_ code: BridgeErrorCode, _ body: () async throws -> Void) async {
            do {
                try await body()
                XCTFail("expected \(code.rawValue)")
            } catch let error as BrowserBridgeError {
                XCTAssertEqual(error.code, code, error.message)
            } catch {
                XCTFail("unexpected \(error)")
            }
        }

        // The element list: controls in shadow roots and same-origin frames, no password field, nothing covered.
        let settledFirst = try await connection.request(.waitSettled, WaitSettledParams(timeoutMs: 5000), as: SettleResult.self, timeout: 7)
        XCTAssertTrue(settledFirst.settled)
        var snap = try await snapshot()
        let names = snap.elements.map(\.name)
        for expected in ["Say hello", "Go to the second page", "Open in a new tab", "Clickable card", "Your name", "Notes",
                         "Rich editor", "Country", "Subscribe", "Accept terms", "Mute", "Shadow action", "Frame action"] {
            XCTAssertTrue(names.contains(expected), "\(expected) missing from \(names)")
        }
        XCTAssertFalse(names.contains("Password"), "password fields are never listed")
        XCTAssertFalse(names.contains("Covered"), "a control under an overlay is not listed")
        XCTAssertEqual(names.filter { $0 == "Accept terms" }.count, 1, "a styled checkbox is listed once")
        XCTAssertEqual(snap.secureRects.count, 1, "the password field is reported for masking")
        XCTAssertEqual(try element(snap, "Can't press").disabled, true)
        XCTAssertEqual(try element(snap, "Country").options, ["United States", "Canada", "Mexico"])
        XCTAssertEqual(try element(snap, "Subscribe").value, "off")
        XCTAssertGreaterThan(snap.viewport.width, 0)
        XCTAssertNotNil(snap.window.frame)

        // What AccessibilityEngine does with it: page controls as accessibility-style elements, numbered after
        // the browser's own, positioned through the window's web area, and pressed through the page.
        let windowFrame = try XCTUnwrap(snap.window.frame)
        let webArea = CGRect(
            x: windowFrame.minX,
            y: windowFrame.maxY - snap.viewport.height,
            width: snap.viewport.width,
            height: snap.viewport.height
        )
        let agent = BrowserPageAgent.shared
        let pending = try XCTUnwrap(agent.beginSnapshot(pid: browser.pid, maxElements: 100))
        let merged = try XCTUnwrap(agent.finishSnapshot(pending, windowFrame: windowFrame, webAreas: [webArea], firstID: 10))
        XCTAssertEqual(merged.nodes.first?.id, 10)
        XCTAssertEqual(merged.secureRects.count, 1)
        let helloNode = try XCTUnwrap(merged.nodes.first { $0.title == "Say hello" })
        XCTAssertEqual(helloNode.role, "Button")
        let cssHello = try XCTUnwrap(try element(snap, "Say hello").cssRect)
        XCTAssertEqual(CGFloat(helloNode.x), webArea.minX + cssHello.minX, accuracy: 1)
        XCTAssertEqual(CGFloat(helloNode.y), webArea.minY + cssHello.minY, accuracy: 1)
        XCTAssertNil(agent.finishSnapshot(
            try XCTUnwrap(agent.beginSnapshot(pid: browser.pid, maxElements: 100)),
            windowFrame: windowFrame,
            webAreas: [CGRect(x: 0, y: 0, width: 300, height: 200)],
            firstID: 1
        ), "no web area of the page's size: positions would be a guess, so the usual path is used")
        agent.replace(with: merged)
        defer { agent.replace(with: nil) }
        let pressed = try XCTUnwrap(agent.press(id: helloNode.id, backgroundOnly: false))
        XCTAssertTrue(pressed.ok, pressed.detail)
        var text = try await pageText()
        XCTAssertTrue(text.contains("hello clicked trusted=false"), text)
        let nameNode = try XCTUnwrap(merged.nodes.first { $0.title == "Your name" })
        XCTAssertEqual(nameNode.role, "TextField")
        let typed = try XCTUnwrap(agent.setValue(id: nameNode.id, value: "Via the agent", backgroundOnly: false))
        XCTAssertTrue(typed.ok, typed.detail)
        XCTAssertEqual(agent.liveValue(id: nameNode.id), .some("Via the agent"))
        let countryNode = try XCTUnwrap(merged.nodes.first { $0.title == "Country" })
        XCTAssertEqual(countryNode.role, "PopUpButton")
        let picked = try XCTUnwrap(agent.setValue(id: countryNode.id, value: "Mexico", backgroundOnly: false))
        XCTAssertTrue(picked.detail.contains("Mexico"), picked.detail)
        let disabledNode = try XCTUnwrap(merged.nodes.first { $0.title == "Can't press" })
        XCTAssertEqual(disabledNode.isEnabled, false)
        let refused = try XCTUnwrap(agent.press(id: disabledNode.id, backgroundOnly: false))
        XCTAssertFalse(refused.ok, "a disabled control is reported, not clicked with the real mouse")
        XCTAssertNil(agent.press(id: 9999, backgroundOnly: false), "ids that are not page elements go to Accessibility")
        // A click at screen pixels inside one listed control goes through the page as well. The front app and
        // the windows on screen are given: a headless browser has no window on screen.
        let cardNode = try XCTUnwrap(merged.nodes.first { $0.title == "Clickable card" })
        let browserWindow = BrowserPageAgent.ScreenWindow(ownerPID: browser.pid, layer: 0, bounds: windowFrame)
        let pixelScene = BrowserPageAgent.ClickScene(frontmostPID: browser.pid, lastInputUptime: 0, ownPID: getpid()) { [browserWindow] }
        let pixelClick = agent.clickListedElement(at: cardNode.center, privacyShieldEnabled: true, excludedAppNames: [], scene: pixelScene)
        XCTAssertEqual(pixelClick?.node.title, "Clickable card")
        text = try await pageText()
        XCTAssertTrue(text.contains("card clicked"), text)
        let agentText = await agent.readText(browserPID: browser.pid, windowFrame: windowFrame, maxChars: 2000, privacyShieldEnabled: true, excludedAppNames: [])
        XCTAssertTrue(agentText?.text.contains("name=Via the agent") == true)
        let agentSettled = await agent.waitForPageSettled(browserPID: browser.pid, timeoutMs: 3000, privacyShieldEnabled: true, excludedAppNames: [])
        XCTAssertEqual(agentSettled, true)
        let elsewhere = await agent.waitForPageSettled(browserPID: 1, timeoutMs: 100, privacyShieldEnabled: true, excludedAppNames: [])
        XCTAssertNil(elsewhere, "no extension in that process")
        // Clicks, typing and choices, all without the real mouse or keyboard.
        _ = try await act(.click, "Say hello", in: snap)
        text = try await pageText()
        XCTAssertTrue(text.contains("hello clicked"), text)

        _ = try await act(.type, "Your name", in: snap) { $0.text = "Ada Lovelace"; $0.replace = true }
        text = try await pageText()
        XCTAssertTrue(text.contains("name=Ada Lovelace"), "the page's input listener saw the typing: \(text)")
        _ = try await act(.type, "Your name", in: snap) { $0.text = "Grace"; $0.replace = true }
        let check1 = try await inspect("Your name", in: snap)
        XCTAssertEqual(check1.value, "Grace")

        _ = try await act(.type, "Notes", in: snap) { $0.text = "Line one"; $0.replace = true }
        let check2 = try await inspect("Notes", in: snap)
        XCTAssertEqual(check2.value, "Line one")
        _ = try await act(.type, "Rich editor", in: snap) { $0.text = "Hello editor"; $0.replace = true }
        let check3 = try await inspect("Rich editor", in: snap)
        XCTAssertEqual(check3.value, "Hello editor")

        let chosen = try await act(.type, "Country", in: snap) { $0.text = "Canada" }
        XCTAssertEqual(chosen.selected, "Canada")
        let check4 = try await pageText().contains("country=ca")
        XCTAssertTrue(check4)
        let chosenAgain = try await act(.select, "Country", in: snap) { $0.option = "mex" }
        XCTAssertEqual(chosenAgain.selected, "Mexico")
        await expectError(.notFound) { _ = try await act(.select, "Country", in: snap) { $0.option = "Atlantis" } }

        _ = try await act(.click, "Subscribe", in: snap)
        let check5 = try await pageText().contains("subscribe=true")
        XCTAssertTrue(check5)
        let check6 = try await inspect("Subscribe", in: snap)
        XCTAssertEqual(check6.value, "on")
        _ = try await act(.click, "Accept terms", in: snap)
        let check7 = try await pageText().contains("terms=true")
        XCTAssertTrue(check7)
        _ = try await act(.type, "Subscribe", in: snap) { $0.text = "off" }
        let check8 = try await inspect("Subscribe", in: snap)
        XCTAssertEqual(check8.value, "off")
        _ = try await act(.click, "Mute", in: snap)
        let check9 = try await inspect("Mute", in: snap)
        XCTAssertEqual(check9.value, "on")

        _ = try await act(.click, "Shadow action", in: snap)
        let check10 = try await pageText().contains("shadow clicked")
        XCTAssertTrue(check10)
        _ = try await act(.click, "Frame action", in: snap)
        let check11 = try await pageText().contains("frame clicked")
        XCTAssertTrue(check11)
        _ = try await act(.click, "Clickable card", in: snap)
        let check12 = try await pageText().contains("card clicked")
        XCTAssertTrue(check12)

        let focused = try await act(.focus, "Your name", in: snap)
        XCTAssertEqual(focused.focused, true)
        await expectError(.disabled) { _ = try await act(.click, "Can't press", in: snap) }
        // Scrolling the page brings the bottom button into the list; first as the `scroll` step does (lines,
        // a point on screen), then by pixels.
        let agentScrolled = await agent.scroll(
            browserPID: browser.pid,
            at: CGPoint(x: webArea.midX, y: webArea.midY),
            lines: -6,
            columns: 0,
            privacyShieldEnabled: true,
            excludedAppNames: []
        )
        XCTAssertEqual(agentScrolled, true)
        let scrolled = try await connection.request(.scroll, ScrollParams(dx: 0, dy: 5000), as: ActionResult.self, timeout: 5)
        XCTAssertEqual(scrolled.moved, true)
        let atEnd = try await connection.request(.scroll, ScrollParams(dx: 0, dy: 5000), as: ActionResult.self, timeout: 5)
        XCTAssertEqual(atEnd.moved, false, "already at the bottom")
        snap = try await snapshot()
        _ = try await act(.click, "Bottom button", in: snap)
        let check13 = try await pageText().contains("bottom clicked")
        XCTAssertTrue(check13)
        _ = try await connection.request(.scroll, ScrollParams(dx: 0, dy: -10000), as: ActionResult.self, timeout: 5)
        snap = try await snapshot()
        // A link that opens a new tab goes through the browser instead of the pop-up blocker.
        let opened = try await act(.click, "Open in a new tab", in: snap)
        XCTAssertNotNil(opened.openedTabId)
        let newTabSettled = try await connection.request(.waitSettled, WaitSettledParams(timeoutMs: 5000), as: SettleResult.self, timeout: 7)
        XCTAssertTrue(newTabSettled.settled)
        let newTab = try await connection.request(.state, TabParams(), as: StateResult.self, timeout: 5)
        XCTAssertTrue(newTab.tab.url.contains("from=new-tab"), newTab.tab.url)
        XCTAssertEqual(newTab.tab.id, opened.openedTabId)
        // Back on the first tab, a same-tab link: the old element ids go stale.
        let reused = try await connection.request(.openTab, OpenTabParams(url: page, reuseHost: true, keepPathIfRoot: false), as: OpenTabResult.self, timeout: 5)
        XCTAssertEqual(reused.reused, true)
        _ = try await connection.request(.waitSettled, WaitSettledParams(timeoutMs: 5000), as: SettleResult.self, timeout: 7)
        snap = try await snapshot()
        _ = try await act(.click, "Go to the second page", in: snap)
        let settled = try await connection.request(.waitSettled, WaitSettledParams(timeoutMs: 5000), as: SettleResult.self, timeout: 7)
        XCTAssertTrue(settled.settled)
        let check14 = try await pageText().contains("You followed the link.")
        XCTAssertTrue(check14)
        await expectError(.staleElement) { _ = try await act(.click, "Say hello", in: snap) }
        // Navigation, then a site on the sensitive list: nothing is read or done there.
        _ = try await connection.request(
            .hello,
            HelloParams(app: "Benson", appVersion: "test", sensitiveHosts: ["bank.localhost"]),
            as: HelloResult.self,
            timeout: 5
        )
        let navigated = try await connection.request(.navigate, NavigateParams(url: "http://bank.localhost:\(web.port)/index.html"), as: OpenTabResult.self, timeout: 5)
        XCTAssertGreaterThan(navigated.tabId, 0)
        _ = try? await connection.request(.waitSettled, WaitSettledParams(timeoutMs: 3000), as: SettleResult.self, timeout: 5)
        await expectError(.sensitiveSite) { _ = try await snapshot() }
        await expectError(.sensitiveSite) { _ = try await pageText() }
        let sensitiveState = try await connection.request(.state, TabParams(), as: StateResult.self, timeout: 5)
        XCTAssertEqual(sensitiveState.page, "sensitive_site")
        await expectError(.badRequest) {
            _ = try await connection.request(.navigate, NavigateParams(url: "javascript:alert(1)"), as: OpenTabResult.self, timeout: 5)
        }
    }
}

/// A minimal HTTP/1.0 file server on 127.0.0.1 for the test pages.
final class TestWebServer: @unchecked Sendable {
    let root: URL
    private(set) var port: UInt16 = 0
    private let fd: Int32

    init(root: URL) throws {
        self.root = root
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BrowserBridgeError(.internal, "socket") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw BrowserBridgeError(.internal, "bind/listen errno \(errno)")
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: addr.sin_port)
        let listener = fd
        let thread = Thread { [root] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread { TestWebServer.serve(client, root: root) }
            }
        }
        thread.start()
    }

    private static func serve(_ client: Int32, root: URL) {
        defer { close(client) }
        var request = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !request.contains(Data("\r\n\r\n".utf8)) && request.count < 65536 {
            let n = read(client, &chunk, chunk.count)
            if n <= 0 { return }
            request.append(contentsOf: chunk[0..<n])
        }
        let line = String(decoding: request.prefix { $0 != 0x0d }, as: UTF8.self)
        let target = line.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        var path = String(target.split(separator: "?").first ?? "/")
        if path == "/" { path = "/index.html" }
        let file = root.appendingPathComponent(String(path.dropFirst()))
        let body: Data
        let status: String
        if !path.contains(".."), let data = try? Data(contentsOf: file) {
            body = data
            status = "200 OK"
        } else {
            body = Data("not found".utf8)
            status = "404 Not Found"
        }
        let head = "HTTP/1.0 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        try? FramedIO.writeAll(fd: client, Data(head.utf8) + body)
    }

    func stop() {
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }
}

/// A browser started with `--remote-debugging-pipe`: DevTools messages on fds 3 (in) and 4 (out),
/// each terminated by a zero byte.
final class BrowserProcess {
    let pid: pid_t
    private let toBrowser: Int32
    private let fromBrowser: Int32
    private var buffer = Data()
    private var nextID = 1

    init(path: String, arguments: [String], environment: [String: String], logFile: String) throws {
        var input: [Int32] = [0, 0]
        var output: [Int32] = [0, 0]
        guard pipe(&input) == 0, pipe(&output) == 0 else { throw BrowserBridgeError(.internal, "pipe") }
        var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logFile, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        posix_spawn_file_actions_adddup2(&actions, input[0], 3)
        posix_spawn_file_actions_adddup2(&actions, output[1], 4)
        var attributes = posix_spawnattr_t(nil as OpaquePointer?)
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Only fds 0 to 4 reach the browser.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        var env = ProcessInfo.processInfo.environment
        for (key, value) in environment { env[key] = value }
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var child: pid_t = 0
        let spawned = posix_spawn(&child, path, &actions, &attributes, argv, envp)
        close(input[0])
        close(output[1])
        guard spawned == 0 else {
            close(input[1])
            close(output[0])
            throw BrowserBridgeError(.internal, "posix_spawn \(spawned)")
        }
        pid = child
        toBrowser = input[1]
        fromBrowser = output[0]
    }

    /// Sends one DevTools command and waits for its answer.
    func cdp(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 15) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        var message = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        message.append(0)
        try FramedIO.writeAll(fd: toBrowser, message)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            while let end = buffer.firstIndex(of: 0) {
                let frame = buffer[buffer.startIndex..<end]
                buffer = Data(buffer[(end + 1)...])
                if let obj = try? JSONSerialization.jsonObject(with: frame) as? [String: Any], obj["id"] as? Int == id {
                    return obj
                }
            }
            var pfd = pollfd(fd: fromBrowser, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 200) > 0 {
                var chunk = [UInt8](repeating: 0, count: 65536)
                let n = read(fromBrowser, &chunk, chunk.count)
                if n <= 0 { break }
                buffer.append(contentsOf: chunk[0..<n])
            }
        }
        throw BrowserBridgeError(.timeout, "\(method) got no answer")
    }

    func terminate() {
        close(toBrowser)
        close(fromBrowser)
        kill(pid, SIGTERM)
        var status: Int32 = 0
        for _ in 0..<40 {
            if waitpid(pid, &status, WNOHANG) == pid { return }
            usleep(50_000)
        }
        kill(pid, SIGKILL)
        waitpid(pid, &status, 0)
    }
}
