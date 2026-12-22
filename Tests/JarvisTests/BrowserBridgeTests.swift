import BrowserBridgeKit
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import JarvisCore

/// The browser protocol, its framing, the local socket, the host manifest and the native host binary.
final class BrowserBridgeTests: XCTestCase {

    // MARK: - Framing

    func testFrameIsLittleEndianLengthThenPayload() {
        let payload = Data(#"{"a":1}"#.utf8)
        let framed = NativeMessageFraming.frame(payload)
        XCTAssertEqual(Array(framed.prefix(4)), [7, 0, 0, 0])
        XCTAssertEqual(framed.dropFirst(4), payload)
        XCTAssertEqual(NativeMessageFraming.length(fromHeader: Data([0x10, 0x27, 0, 0])), 10_000)
    }

    func testDecoderSplitsChunkedStreamIntoFrames() throws {
        let one = Data(#"{"id":1}"#.utf8)
        let two = Data(#"{"id":2,"ok":true}"#.utf8)
        let stream = NativeMessageFraming.frame(one) + NativeMessageFraming.frame(two) + NativeMessageFraming.frame(Data())
        var decoder = FrameDecoder()
        var frames: [Data] = []
        // Byte by byte, the worst case for a stream reader.
        for byte in stream {
            frames += try decoder.append(Data([byte]))
        }
        XCTAssertEqual(frames, [one, two, Data()])
        XCTAssertEqual(decoder.pendingBytes, 0)
    }

    func testDecoderRejectsOversizedFrame() {
        var decoder = FrameDecoder(maxFrameBytes: 16)
        var header = UInt32(17).littleEndian
        let data = Data(bytes: &header, count: 4)
        XCTAssertThrowsError(try decoder.append(data)) { error in
            XCTAssertEqual(error as? NativeMessageFraming.FramingError, .tooLarge(17))
        }
    }

    func testFramedIOOverPipeReadsFramesThenEndOfFile() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        let readEnd = fds[0]
        let writeEnd = fds[1]
        let payload = Data(String(repeating: "x", count: 70_000).utf8)
        try FramedIO.writeFrame(fd: writeEnd, Data("{}".utf8), maxBytes: 1 << 20)
        let writer = Thread {
            try? FramedIO.writeFrame(fd: writeEnd, payload, maxBytes: 1 << 20)
            close(writeEnd)
        }
        writer.start()
        XCTAssertEqual(try FramedIO.readFrame(fd: readEnd, maxBytes: 1 << 20), Data("{}".utf8))
        XCTAssertEqual(try FramedIO.readFrame(fd: readEnd, maxBytes: 1 << 20), payload)
        XCTAssertNil(try FramedIO.readFrame(fd: readEnd, maxBytes: 1 << 20))
        close(readEnd)
    }

    func testFramedIORejectsWritesAboveTheLimit() {
        XCTAssertThrowsError(try FramedIO.writeFrame(fd: -1, Data(count: 11), maxBytes: 10)) { error in
            XCTAssertEqual(error as? NativeMessageFraming.FramingError, .tooLarge(11))
        }
    }

    // MARK: - Protocol

    func testRequestEncodesVersionIdMethodAndParams() throws {
        let data = try JSONEncoder().encode(BridgeRequest(id: 7, method: .snapshot, params: SnapshotParams(maxElements: 90)))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["v"] as? Int, 1)
        XCTAssertEqual(obj["id"] as? Int, 7)
        XCTAssertEqual(obj["method"] as? String, "snapshot")
        XCTAssertEqual((obj["params"] as? [String: Any])?["maxElements"] as? Int, 90)
        // Optional parameters that are not set are left out, not sent as null.
        XCTAssertNil((obj["params"] as? [String: Any])?["tabId"])
    }

    func testElementParamsCarryOnlyWhatIsSet() throws {
        var params = ElementParams(tabId: 3, id: "e12", docId: "doc-1234567")
        params.text = "Ada"
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["tabId", "id", "docId", "text"])
    }

    func testResponseDecodesResultAndError() throws {
        let ok = Data(#"{"v":1,"id":4,"ok":true,"result":{"settled":true,"readyState":"complete","waitedMs":310,"tabId":9}}"#.utf8)
        let settled = try JSONDecoder().decode(BridgeResponse<SettleResult>.self, from: ok).unwrap()
        XCTAssertTrue(settled.settled)
        XCTAssertEqual(settled.readyState, "complete")
        XCTAssertEqual(settled.waitedMs, 310)
        XCTAssertEqual(settled.tabId, 9)

        let failed = Data(#"{"v":1,"id":5,"ok":false,"error":{"code":"sensitive_site","message":"no"}}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(BridgeResponse<SettleResult>.self, from: failed).unwrap()) { error in
            XCTAssertEqual((error as? BrowserBridgeError)?.code, .sensitiveSite)
        }
        let header = try JSONDecoder().decode(BridgeHeader.self, from: failed)
        XCTAssertEqual(header.id, 5)
        XCTAssertEqual(header.ok, false)
    }

    func testUnknownErrorCodesAreKeptAsUnknown() {
        let info = BridgeErrorInfo(code: "something_new", message: "later version")
        XCTAssertEqual(info.knownCode, .unknown)
        XCTAssertTrue(BrowserBridgeError(info).code.allowsFallback)
    }

    func testOnlyRefusalsThatMeanSomethingSkipTheFallback() {
        // The page changed, the control is covered, disabled or a password field, or the site is a bank or
        // password manager (hidden like a hidden app): report, do not click blind.
        for code in [BridgeErrorCode.staleElement, .navigated, .notVisible, .disabled, .passwordField, .notEditable, .notFound, .sensitiveSite] {
            XCTAssertFalse(code.allowsFallback, code.rawValue)
        }
        // The extension could not do it: Benson's usual path still can.
        for code in [BridgeErrorCode.notConnected, .timeout, .internal, .unsupported, .restrictedPage, .incognito] {
            XCTAssertTrue(code.allowsFallback, code.rawValue)
        }
    }

    func testExtensionIDFromOrigin() {
        let dev = BrowserBridgeProtocol.developmentExtensionID
        XCTAssertEqual(BrowserBridgeProtocol.extensionID(fromOrigin: "chrome-extension://\(dev)/"), dev)
        XCTAssertEqual(BrowserBridgeProtocol.extensionID(fromOrigin: "chrome-extension://\(dev)"), dev)
        XCTAssertNil(BrowserBridgeProtocol.extensionID(fromOrigin: "https://\(dev)/"))
        XCTAssertNil(BrowserBridgeProtocol.extensionID(fromOrigin: "chrome-extension://abc/"))
        XCTAssertNil(BrowserBridgeProtocol.extensionID(fromOrigin: "chrome-extension://zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz/"))
        XCTAssertTrue(BrowserBridgeProtocol.isAllowedOrigin("chrome-extension://\(dev)/"))
        XCTAssertFalse(BrowserBridgeProtocol.isAllowedOrigin("chrome-extension://\(String(repeating: "a", count: 32))/"))
    }

    func testDevelopmentIDMatchesTheManifestKey() throws {
        // The id Chrome gives an unpacked extension: SHA-256 of its public key, first 32 hex digits as a to p.
        let manifestURL = Self.repoRoot.appendingPathComponent("browser-extension/extension/manifest.json")
        let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        let key = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(manifest["key"] as? String)))
        let id = Self.sha256(key).prefix(16).flatMap { byte in [byte >> 4, byte & 0x0f] }
            .map { String(UnicodeScalar(UInt8(ascii: "a") + $0)) }.joined()
        XCTAssertEqual(id, BrowserBridgeProtocol.developmentExtensionID)
        XCTAssertEqual(manifest["manifest_version"] as? Int, 3)
    }

    func testHostNameMatchesTheExtension() throws {
        let protocolJS = try String(contentsOf: Self.repoRoot.appendingPathComponent("browser-extension/extension/lib/protocol.js"), encoding: .utf8)
        XCTAssertTrue(protocolJS.contains("export const HOST_NAME = '\(BrowserBridgeProtocol.hostName)';"))
        XCTAssertTrue(protocolJS.contains("export const PROTOCOL_VERSION = \(BrowserBridgeProtocol.version);"))
        for method in BridgeMethod.allCases {
            XCTAssertTrue(protocolJS.contains("'\(method.rawValue)'"), method.rawValue)
        }
    }

    // MARK: - Host manifest

    func testManifestNamesOnlyBensonsExtension() throws {
        let data = NativeHostInstaller.manifestData(hostPath: "/Applications/Benson.app/Contents/Helpers/benson-browser-host")
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["name"] as? String, BrowserBridgeProtocol.hostName)
        XCTAssertEqual(obj["type"] as? String, "stdio")
        XCTAssertEqual(obj["path"] as? String, "/Applications/Benson.app/Contents/Helpers/benson-browser-host")
        let origins = try XCTUnwrap(obj["allowed_origins"] as? [String])
        XCTAssertEqual(origins, BrowserBridgeProtocol.allowedOrigins)
        XCTAssertTrue(origins.allSatisfy { !$0.contains("*") && BrowserBridgeProtocol.isAllowedOrigin($0) })
    }

    func testInstallWritesOnlyForBrowsersThatExistAndOnlyOnce() throws {
        let support = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: support) }
        let fm = FileManager.default
        try fm.createDirectory(at: support.appendingPathComponent("BraveSoftware/Brave-Browser"), withIntermediateDirectories: true)
        try fm.createDirectory(at: support.appendingPathComponent("Arc/User Data"), withIntermediateDirectories: true)

        let first = NativeHostInstaller.install(hostPath: "/tmp/host", applicationSupport: support)
        XCTAssertEqual(Set(first), ["Brave", "Arc"])
        let brave = support.appendingPathComponent("BraveSoftware/Brave-Browser/NativeMessagingHosts/\(NativeHostInstaller.manifestFileName)")
        XCTAssertEqual(try Data(contentsOf: brave), NativeHostInstaller.manifestData(hostPath: "/tmp/host"))
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("Google/Chrome").path), "no folder for a browser that is not there")

        XCTAssertEqual(NativeHostInstaller.install(hostPath: "/tmp/host", applicationSupport: support), [])
        XCTAssertEqual(Set(NativeHostInstaller.install(hostPath: "/tmp/other", applicationSupport: support)), ["Brave", "Arc"])
    }

    func testBundledHostPathNeedsAnAppBundle() {
        XCTAssertNil(NativeHostInstaller.bundledHostPath(bundle: Bundle(for: Self.self)))
    }

    // MARK: - Local socket

    func testSocketIsPrivateToTheUser() throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("bridge/b.sock").path
        let listener = try BridgeSocket.listen(at: path)
        defer { close(listener) }

        var st = stat()
        XCTAssertEqual(lstat((path as NSString).deletingLastPathComponent, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(lstat(path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFSOCK)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let client = try XCTUnwrap(BridgeSocket.connect(to: path))
        defer { close(client) }
        let server = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(server, 0)
        defer { close(server) }
        XCTAssertEqual(BridgeSocket.peerUID(server), getuid())
        XCTAssertEqual(BridgeSocket.peerPID(server), getpid())
        XCTAssertEqual(BridgeSocket.parentPID(of: getpid()), getppid())

        // A stale socket file from a crash is replaced, not an error.
        close(listener)
        let again = try BridgeSocket.listen(at: path)
        close(again)
        XCTAssertNil(BridgeSocket.connect(to: dir.appendingPathComponent("missing.sock").path))
    }

    func testSocketRefusesSomethingElseAtItsPath() throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("b.sock").path
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data("x".utf8)))
        XCTAssertThrowsError(try BridgeSocket.listen(at: path))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "x")
    }

    func testDefaultSocketPathAndOverride() {
        let path = BridgeSocket.defaultPath(environment: [:])
        XCTAssertTrue(path.hasSuffix("/Library/Application Support/Benson/Browser/bridge.sock") || path.hasSuffix("benson-browser.sock"))
        XCTAssertLessThanOrEqual(path.utf8.count, BridgeSocket.maxPathBytes)
        XCTAssertEqual(BridgeSocket.defaultPath(environment: [BridgeSocket.pathEnvironmentKey: "/tmp/x.sock"]), "/tmp/x.sock")
    }

    // MARK: - The host binary, between a fake browser and Benson's bridge

    /// Starts the real `BensonBrowserHost` with pipes standing in for the browser, and Benson's bridge on a
    /// temporary socket. Checks the host's messages both ways: status, hello, a request and its answer.
    func testHostRelaysBetweenBrowserAndBenson() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appendingPathComponent("b.sock").path
        let host = try Self.startHost(socketPath: socketPath)
        defer { host.stop() }

        // No Benson yet: the host tells the extension.
        let first = try host.readMessage()
        XCTAssertEqual(first["event"] as? String, "benson")
        XCTAssertEqual((first["data"] as? [String: Any])?["connected"] as? Bool, false)

        let bridge = BrowserBridge()
        bridge.start(socketPath: socketPath, installHostManifests: false)
        defer { bridge.stop() }

        let connected = try host.readMessage()
        XCTAssertEqual(connected["event"] as? String, "benson")
        XCTAssertEqual((connected["data"] as? [String: Any])?["connected"] as? Bool, true)

        // Benson greets the extension through the host.
        let hello = try host.readMessage()
        XCTAssertEqual(hello["method"] as? String, "hello")
        XCTAssertEqual(hello["v"] as? Int, 1)
        let helloID = try XCTUnwrap(hello["id"] as? Int)
        try host.send([
            "v": 1, "id": helloID, "ok": true,
            "result": [
                "protocol": 1,
                "extension": ["id": BrowserBridgeProtocol.developmentExtensionID, "version": "1.0.0"],
                "browser": ["name": "Test Browser"],
                "methods": ["hello", "state"]
            ]
        ])
        let connection = try await Self.waitForConnection(bridge)
        XCTAssertEqual(connection.hello?.browser.name, "Test Browser")
        XCTAssertEqual(connection.browserPID, getpid(), "the host's parent is the browser: here, this test")
        XCTAssertEqual(connection.hostHello?.origin, "chrome-extension://\(BrowserBridgeProtocol.developmentExtensionID)/")

        // A request out, the answer back by id.
        async let answer = connection.request(.readText, ReadTextParams(maxChars: 500), as: TextResult.self, timeout: 5)
        let request = try host.readMessage()
        XCTAssertEqual(request["method"] as? String, "readText")
        XCTAssertEqual((request["params"] as? [String: Any])?["maxChars"] as? Int, 500)
        try host.send(["v": 1, "id": try XCTUnwrap(request["id"] as? Int), "ok": true, "result": ["text": "Hello page", "truncated": false]])
        let text = try await answer
        XCTAssertEqual(text.text, "Hello page")

        // An error answer surfaces as its code.
        async let refused = connection.request(.snapshot, SnapshotParams(maxElements: 10), as: PageSnapshot.self, timeout: 5)
        let snapshotRequest = try host.readMessage()
        try host.send(["v": 1, "id": try XCTUnwrap(snapshotRequest["id"] as? Int), "ok": false, "error": ["code": "sensitive_site", "message": "bank"]])
        do {
            _ = try await refused
            XCTFail("expected an error")
        } catch let error as BrowserBridgeError {
            XCTAssertEqual(error.code, .sensitiveSite)
        }

        // No answer: the request times out instead of hanging.
        do {
            _ = try await connection.request(.state, TabParams(), as: StateResult.self, timeout: 0.3)
            XCTFail("expected a timeout")
        } catch let error as BrowserBridgeError {
            XCTAssertEqual(error.code, .timeout)
        }
        _ = try host.readMessage()

        // The browser closes the pipe: the host exits and Benson drops the connection.
        host.closeInput()
        XCTAssertEqual(host.waitForExit(), 0)
        for _ in 0..<50 where !bridge.readyConnections().isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(bridge.readyConnections().isEmpty)
    }

    func testHostRefusesOtherCallers() throws {
        let process = Process()
        process.executableURL = Self.hostBinary
        process.arguments = ["chrome-extension://\(String(repeating: "b", count: 32))/"]
        process.standardInput = Pipe()
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 2)
    }

    func testBridgeIgnoresAHostForAnotherExtension() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appendingPathComponent("b.sock").path
        let bridge = BrowserBridge()
        bridge.start(socketPath: socketPath, installHostManifests: false)
        defer { bridge.stop() }
        let fd = try XCTUnwrap(BridgeSocket.connect(to: socketPath))
        defer { close(fd) }
        let hello = HostHello(name: "x", version: "1", origin: "chrome-extension://\(String(repeating: "c", count: 32))/", browserPID: 1, pid: getpid())
        try FramedIO.writeFrame(fd: fd, try JSONEncoder().encode(BridgeEvent(event: "host", data: hello)), maxBytes: 1 << 20)
        // Benson hangs up instead of greeting it.
        XCTAssertNil(try? FramedIO.readFrame(fd: fd, maxBytes: 1 << 20))
        XCTAssertTrue(bridge.readyConnections().isEmpty)
    }

    // MARK: - Page geometry and elements

    func testGeometryMatchesTheWebAreaAtThePageZoom() throws {
        let viewport = PageViewport(width: 800, height: 600)
        let sidePanel = CGRect(x: 1300, y: 100, width: 320, height: 900)
        let page = CGRect(x: 100, y: 180, width: 1200, height: 900)
        let geometry = try XCTUnwrap(PageGeometry.resolve(viewport: viewport, zoom: 1.5, webAreas: [sidePanel, page]))
        XCTAssertEqual(geometry.area, page)
        XCTAssertEqual(geometry.scale, 1.5)
        let rect = geometry.screenRect(CGRect(x: 10, y: 20, width: 100, height: 40))
        XCTAssertEqual(rect, CGRect(x: 115, y: 210, width: 150, height: 60))
        let back = geometry.cssPoint(CGPoint(x: rect.minX, y: rect.minY))
        XCTAssertEqual(back.x, 10, accuracy: 0.001)
        XCTAssertEqual(back.y, 20, accuracy: 0.001)

        XCTAssertNil(PageGeometry.resolve(viewport: viewport, zoom: 1, webAreas: [page]), "a viewport that fits no web area is not guessed")
        XCTAssertNil(PageGeometry.resolve(viewport: viewport, zoom: 1, webAreas: []))
    }

    func testGeometryFollowsPinchZoom() throws {
        let viewport = PageViewport(width: 1000, height: 800, vvScale: 2, vvLeft: 100, vvTop: 50)
        let geometry = try XCTUnwrap(PageGeometry.resolve(viewport: viewport, zoom: 1, webAreas: [CGRect(x: 0, y: 80, width: 1000, height: 800)]))
        XCTAssertEqual(geometry.screenRect(CGRect(x: 150, y: 100, width: 10, height: 10)), CGRect(x: 100, y: 180, width: 20, height: 20))
    }

    func testSameWindowTolerance() {
        let a = CGRect(x: 10, y: 20, width: 1200, height: 900)
        XCTAssertTrue(PageGeometry.sameWindow(a, a.offsetBy(dx: 8, dy: -8)))
        XCTAssertFalse(PageGeometry.sameWindow(a, a.offsetBy(dx: 300, dy: 0)))
    }

    func testPageElementsBecomeAccessibilityStyleNodes() throws {
        let geometry = PageGeometry(area: CGRect(x: 100, y: 200, width: 1000, height: 700), scale: 1)
        func node(_ e: PageElement, id: Int = 5) -> AXNodeSnapshot? { BrowserPageAgent.node(for: e, id: id, geometry: geometry) }

        let button = try XCTUnwrap(node(PageElement(id: "e1", role: "button", name: "Send", rect: [10, 20, 80, 30])))
        XCTAssertEqual(button.id, 5)
        XCTAssertEqual(button.role, "Button")
        XCTAssertEqual(button.title, "Send")
        XCTAssertEqual([button.x, button.y, button.w, button.h], [110, 220, 80, 30])
        XCTAssertNil(button.isEnabled)

        let disabled = try XCTUnwrap(node(PageElement(id: "e2", role: "button", name: "Pay", rect: [0, 0, 10, 10], disabled: true)))
        XCTAssertEqual(disabled.isEnabled, false)

        let field = try XCTUnwrap(node(PageElement(id: "e3", role: "textbox", name: "", rect: [0, 0, 200, 20], focused: true)))
        XCTAssertEqual(field.role, "TextField")
        XCTAssertEqual(field.title, "(unlabeled)")
        XCTAssertTrue(field.isFocused)

        XCTAssertNil(node(PageElement(id: "e4", role: "button", name: "  ", rect: [0, 0, 10, 10])), "an unnamed button says nothing")
        XCTAssertNil(node(PageElement(id: "e5", role: "link", name: "Off screen", rect: [2000, 0, 10, 10])))

        let select = try XCTUnwrap(node(PageElement(id: "e6", role: "combobox", name: "Country", rect: [0, 0, 90, 20], value: "Canada", options: ["United States", "Canada"])))
        XCTAssertEqual(select.role, "PopUpButton")
        XCTAssertEqual(select.value, "Canada")

        let toggle = try XCTUnwrap(node(PageElement(id: "e7", role: "switch", name: "Wi-Fi", rect: [0, 0, 30, 20], value: "on")))
        XCTAssertEqual(toggle.role, "Switch")
        XCTAssertEqual(toggle.value, "on")

        // Clipped to the web area.
        let edge = try XCTUnwrap(node(PageElement(id: "e8", role: "button", name: "Edge", rect: [980, 690, 50, 50])))
        XCTAssertEqual([edge.x, edge.y, edge.w, edge.h], [1080, 890, 20, 10])
    }

    func testRoleNamesFollowAccessibility() {
        func role(_ r: String, multiline: Bool? = nil) -> String {
            BrowserPageAgent.axRole(for: PageElement(id: "e1", role: r, name: "x", rect: [0, 0, 1, 1], multiline: multiline))
        }
        XCTAssertEqual(role("link"), "Link")
        XCTAssertEqual(role("checkbox"), "CheckBox")
        XCTAssertEqual(role("radio"), "RadioButton")
        XCTAssertEqual(role("textbox"), "TextField")
        XCTAssertEqual(role("textbox", multiline: true), "TextArea")
        XCTAssertEqual(role("searchbox"), "SearchField")
        XCTAssertEqual(role("tab"), "Tab")
        XCTAssertEqual(role("option"), "MenuItem")
        XCTAssertEqual(role("slider"), "Slider")
        XCTAssertEqual(role("treeitem"), "Row")
        XCTAssertEqual(role("whatever"), "Button")
        for r in ["link", "checkbox", "radio", "textbox", "searchbox", "tab", "menuitem", "slider", "button"] {
            XCTAssertTrue(TargetResolver.isInteractive(role: role(r)), r)
        }
    }

    func testMergeNumbersElementsAfterTheBrowserControls() throws {
        let json = """
        {"tab":{"id":4,"windowId":1,"url":"https://example.com/","title":"Example"},
         "window":{"id":1,"focused":true,"left":0,"top":0,"width":1000,"height":800},
         "zoom":1,"docId":"doc-12345678","url":"https://example.com/","title":"Example",
         "viewport":{"width":1000,"height":700},
         "elements":[{"id":"e1","role":"button","name":"One","rect":[0,0,10,10]},
                     {"id":"e2","role":"button","name":"","rect":[0,0,10,10]},
                     {"id":"e3","role":"link","name":"Two","rect":[20,20,10,10]}],
         "secureRects":[[5,5,100,20]]}
        """
        let snapshot = try JSONDecoder().decode(PageSnapshot.self, from: Data(json.utf8))
        let geometry = PageGeometry(area: CGRect(x: 0, y: 100, width: 1000, height: 700), scale: 1)
        let connection = BrowserConnection(id: 1, fd: -1, browserPID: 1, browserBundleID: "", browserAppName: "")
        let merged = BrowserPageAgent.merge(snapshot, connection: connection, geometry: geometry, firstID: 7)
        XCTAssertEqual(merged.nodes.map(\.id), [7, 8])
        XCTAssertEqual(merged.nodes.map(\.title), ["One", "Two"])
        XCTAssertEqual(merged.refs[8]?.elementID, "e3")
        XCTAssertEqual(merged.refs[8]?.docId, "doc-12345678")
        XCTAssertEqual(merged.refs[8]?.tabId, 4)
        XCTAssertEqual(merged.secureRects, [CGRect(x: 5, y: 105, width: 100, height: 20)])
    }

    func testOnlyTheFocusedFrontWindowIsUsed() throws {
        func window(_ json: String) throws -> WindowInfo { try JSONDecoder().decode(WindowInfo.self, from: Data(json.utf8)) }
        let front = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let focused = try window(#"{"id":1,"focused":true,"left":0,"top":25,"width":1440,"height":875}"#)
        XCTAssertTrue(BrowserPageAgent.showsFrontWindow(focused, windowFrame: front))
        XCTAssertTrue(BrowserPageAgent.showsFrontWindow(focused, windowFrame: nil))
        // A private window the extension cannot see, maximized exactly over a normal one: same frame, not focused.
        let behind = try window(#"{"id":2,"focused":false,"left":0,"top":25,"width":1440,"height":875}"#)
        XCTAssertFalse(BrowserPageAgent.showsFrontWindow(behind, windowFrame: front))
        let elsewhere = try window(#"{"id":3,"focused":true,"left":900,"top":25,"width":500,"height":400}"#)
        XCTAssertFalse(BrowserPageAgent.showsFrontWindow(elsewhere, windowFrame: front))
    }

    func testPagesMostlyFromOtherSitesUseTheBrowsersTree() throws {
        func snapshot(frames: String) throws -> PageSnapshot {
            let json = """
            {"tab":{"id":1,"windowId":1,"url":"https://a.example/","title":""},"window":{"id":1,"focused":true},
             "docId":"doc-12345678","url":"https://a.example/","title":"","viewport":{"width":1000,"height":800},
             "elements":[],"secureRects":[],"opaqueFrames":\(frames)}
            """
            return try JSONDecoder().decode(PageSnapshot.self, from: Data(json.utf8))
        }
        XCTAssertTrue(BrowserPageAgent.mostlyOtherSites(try snapshot(frames: "[[0,0,1000,500]]")))
        XCTAssertFalse(BrowserPageAgent.mostlyOtherSites(try snapshot(frames: "[[0,0,300,250]]")), "an ad or a video")
        XCTAssertFalse(BrowserPageAgent.mostlyOtherSites(try snapshot(frames: "[]")))
    }

    // MARK: - Helpers

    static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static var hostBinary: URL {
        Bundle(for: BrowserBridgeTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("BensonBrowserHost")
    }

    static func makeTempDirectory() throws -> URL {
        // Short: a socket path must fit in 104 bytes.
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bb-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func sha256(_ data: Data) -> [UInt8] {
        Array(SHA256.hash(data: data))
    }

    static func waitForConnection(_ bridge: BrowserBridge, timeout: TimeInterval = 10) async throws -> BrowserConnection {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let connection = bridge.readyConnections().first { return connection }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw BrowserBridgeError(.timeout, "the host never connected")
    }

    /// The host process, with its stdin and stdout as the "browser" side.
    final class HostProcess {
        let process = Process()
        private let toHost = Pipe()
        private let fromHost = Pipe()

        func send(_ object: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try FramedIO.writeFrame(fd: toHost.fileHandleForWriting.fileDescriptor, data, maxBytes: 1 << 20)
        }

        func readMessage() throws -> [String: Any] {
            guard let frame = try FramedIO.readFrame(fd: fromHost.fileHandleForReading.fileDescriptor, maxBytes: 1 << 20),
                  let obj = try JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
                throw BrowserBridgeError(.invalidResponse, "the host closed its output")
            }
            return obj
        }

        func closeInput() {
            try? toHost.fileHandleForWriting.close()
        }

        func waitForExit() -> Int32 {
            process.waitUntilExit()
            return process.terminationStatus
        }

        func stop() {
            if process.isRunning { process.terminate() }
        }

        init(socketPath: String) throws {
            process.executableURL = BrowserBridgeTests.hostBinary
            process.arguments = ["chrome-extension://\(BrowserBridgeProtocol.developmentExtensionID)/"]
            var env = ProcessInfo.processInfo.environment
            env[BridgeSocket.pathEnvironmentKey] = socketPath
            process.environment = env
            process.standardInput = toHost
            process.standardOutput = fromHost
            process.standardError = FileHandle.nullDevice
            try process.run()
        }
    }

    static func startHost(socketPath: String) throws -> HostProcess {
        try HostProcess(socketPath: socketPath)
    }
}
