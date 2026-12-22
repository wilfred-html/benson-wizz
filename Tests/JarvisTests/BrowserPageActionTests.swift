import BrowserBridgeKit
import Foundation
import XCTest
@testable import JarvisCore

/// Page actions through a fake extension: the real host binary sits between this test (playing the browser
/// and the extension) and Benson's bridge, as in `BrowserBridgeTests`.
final class BrowserPageActionTests: XCTestCase {
    // MARK: - Smart waiting

    func testPagePressAndTypingNoteTheirInputForSmartWaiting() async throws {
        let fake = try await FakeExtension.start()
        defer { fake.stop() }
        let agent = BrowserPageAgent()
        agent.replace(with: try Self.page(on: fake.connection))

        // Smart waiting judges a step from its input on; a press through the page has no real input.
        let beforePress = ProcessInfo.processInfo.systemUptime
        let press = Task.detached { agent.press(id: 7, backgroundOnly: false) }
        let click = try fake.answerNext(result: ["point": [60, 30]])
        XCTAssertEqual(click["method"] as? String, "click")
        let pressed = await press.value
        XCTAssertEqual(pressed?.ok, true, pressed?.detail ?? "")
        XCTAssertGreaterThanOrEqual(InputClock.lastInputUptime, beforePress)

        let beforeTyping = ProcessInfo.processInfo.systemUptime
        let typing = Task.detached { agent.setValue(id: 9, value: "Ada", backgroundOnly: false) }
        let type = try fake.answerNext(result: ["length": 3, "matches": true])
        XCTAssertEqual(type["method"] as? String, "type")
        let typed = await typing.value
        XCTAssertEqual(typed?.ok, true, typed?.detail ?? "")
        XCTAssertGreaterThanOrEqual(InputClock.lastInputUptime, beforeTyping)
    }

    // MARK: - A click at screen pixels on a listed element

    typealias ScreenWindow = BrowserPageAgent.ScreenWindow

    func testOnlyTheOneElementContainingThePointIsPicked() {
        let card = Self.node(1, x: 0, y: 0, w: 300, h: 100)
        let button = Self.node(2, x: 20, y: 20, w: 80, h: 30)
        let link = Self.node(3, x: 400, y: 0, w: 80, h: 20)
        let nodes = [card, button, link]
        XCTAssertEqual(BrowserPageAgent.soleElementID(containing: CGPoint(x: 410, y: 10), in: nodes), 3)
        XCTAssertEqual(BrowserPageAgent.soleElementID(containing: CGPoint(x: 200, y: 80), in: nodes), 1, "the card, away from its button")
        XCTAssertNil(
            BrowserPageAgent.soleElementID(containing: CGPoint(x: 30, y: 30), in: nodes),
            "a button inside a clickable card: which of the two a real click reaches is not known"
        )
        XCTAssertNil(BrowserPageAgent.soleElementID(containing: CGPoint(x: 700, y: 500), in: nodes), "nothing listed there")
        XCTAssertNil(BrowserPageAgent.soleElementID(containing: CGPoint(x: 500, y: 0), in: [Self.node(4, x: 500, y: 0, w: 0, h: 0)]))
    }

    func testTheClickMustReachTheBrowserWindowShowingThePage() {
        let browser: pid_t = 500, benson: pid_t = 600, other: pid_t = 700
        let window = ScreenWindow(ownerPID: browser, layer: 0, bounds: Self.browserWindow)
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        func reaches(_ windows: [ScreenWindow]) -> Bool {
            BrowserPageAgent.clickReachesPage(at: CGPoint(x: 50, y: 130), pageArea: Self.pageArea, browserPID: browser, windows: windows, ownPID: benson)
        }
        XCTAssertTrue(reaches([window]))
        // Benson's own overlays, invisible windows, and the screen-wide windows of the Dock, the menu bar and
        // screenshot tools let clicks through.
        XCTAssertTrue(reaches([
            ScreenWindow(ownerPID: benson, layer: 0, bounds: screen),
            ScreenWindow(ownerPID: other, layer: 25, bounds: CGRect(x: 0, y: 0, width: 1512, height: 33)),
            ScreenWindow(ownerPID: other, layer: 24, bounds: screen),
            ScreenWindow(ownerPID: other, layer: 20, bounds: screen),
            ScreenWindow(ownerPID: other, layer: 0, bounds: screen, alpha: 0),
            window
        ]))
        XCTAssertTrue(reaches([ScreenWindow(ownerPID: other, layer: 0, bounds: CGRect(x: 1100, y: 100, width: 300, height: 300)), window]), "elsewhere on screen")
        // Another app's window or floating panel over the point, or a pop-up of the browser itself: the real click.
        XCTAssertFalse(reaches([ScreenWindow(ownerPID: other, layer: 0, bounds: CGRect(x: 0, y: 100, width: 400, height: 300)), window]))
        XCTAssertFalse(reaches([ScreenWindow(ownerPID: other, layer: 3, bounds: CGRect(x: 40, y: 120, width: 100, height: 100)), window]))
        XCTAssertFalse(reaches([ScreenWindow(ownerPID: browser, layer: 101, bounds: CGRect(x: 10, y: 120, width: 300, height: 200)), window]), "an autofill list")
        XCTAssertFalse(reaches([ScreenWindow(ownerPID: browser, layer: 0, bounds: CGRect(x: 0, y: 25, width: 400, height: 300))]), "another browser window")
        XCTAssertFalse(reaches([]))
    }

    func testAPixelClickGoesThroughThePageOnlyWhenNothingCanHaveMovedIt() {
        let browser: pid_t = 500
        let nodes = [
            Self.node(7, x: 10, y: 110, w: 100, h: 40),
            Self.node(10, x: 400, y: 110, w: 300, h: 100),
            Self.node(11, x: 420, y: 120, w: 60, h: 30)
        ]
        let windowReads = Counter()
        func target(_ point: CGPoint, readAt: Double = 10, lastInput: Double = 5, front: pid_t = browser) -> Int? {
            let window = ScreenWindow(ownerPID: browser, layer: 0, bounds: Self.browserWindow)
            let scene = BrowserPageAgent.ClickScene(frontmostPID: front, lastInputUptime: lastInput, ownPID: 600) {
                windowReads.bump()
                return [window]
            }
            return BrowserPageAgent.pixelClickTarget(at: point, nodes: nodes, pageArea: Self.pageArea, browserPID: browser, readAt: readAt, scene: scene)
        }
        XCTAssertEqual(target(CGPoint(x: 50, y: 130)), 7)
        XCTAssertEqual(target(CGPoint(x: 600, y: 190)), 10, "the card, away from its button")
        XCTAssertEqual(windowReads.value, 2)
        XCTAssertNil(target(CGPoint(x: 50, y: 130), lastInput: 12), "a step ran after the page was read")
        XCTAssertNil(target(CGPoint(x: 50, y: 130), readAt: 0), "when the page was read is not known")
        XCTAssertNil(target(CGPoint(x: 50, y: 130), front: 700), "the browser is not in front")
        XCTAssertNil(target(CGPoint(x: 430, y: 130)), "a button inside a clickable card")
        XCTAssertNil(target(CGPoint(x: 900, y: 700)), "nothing listed there")
        XCTAssertEqual(windowReads.value, 2, "the window list is read only once everything else allows the click")
    }

    func testThePixelClicksControlIsKnownForTheSafetyCheck() throws {
        let agent = BrowserPageAgent()
        let connection = BrowserConnection(id: 1, fd: -1, browserPID: 1, browserBundleID: "", browserAppName: "")
        agent.replace(with: try Self.page(on: connection))
        XCTAssertEqual(agent.listedElement(containing: CGPoint(x: 50, y: 130))?.title, "Send")
        XCTAssertEqual(agent.listedElement(containing: CGPoint(x: 600, y: 190))?.title, "Card")
        XCTAssertNil(agent.listedElement(containing: CGPoint(x: 430, y: 130)), "a button inside a card")
        XCTAssertNil(agent.listedElement(containing: CGPoint(x: 900, y: 700)))
        agent.replace(with: nil)
        XCTAssertNil(agent.listedElement(containing: CGPoint(x: 50, y: 130)))
    }

    func testAPixelClickOnTheOneListedElementThereGoesThroughThePage() async throws {
        let fake = try await FakeExtension.start()
        defer { fake.stop() }
        let agent = BrowserPageAgent()
        agent.replace(with: try Self.page(on: fake.connection))
        let scene = Self.scene()

        // Inside "Send" (on screen at 10,110, 100 x 40) and nothing else.
        let click = Task.detached {
            agent.clickListedElement(at: CGPoint(x: 50, y: 130), privacyShieldEnabled: true, excludedAppNames: [], scene: scene)
        }
        let request = try fake.answerNext(result: ["point": [40, 30], "openedTabId": 12])
        XCTAssertEqual(request["method"] as? String, "click")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["id"] as? String, "e1")
        XCTAssertEqual(params["docId"] as? String, "doc-12345678")
        XCTAssertEqual(params["tabId"] as? Int, 4)
        XCTAssertNil(params["count"], "one left click")
        XCTAssertNil(params["button"], "one left click")
        let clicked = await click.value
        XCTAssertEqual(clicked?.node.title, "Send")
        XCTAssertEqual(clicked?.node.id, 7)
        XCTAssertEqual(clicked?.openedTab, true)
    }

    func testAPixelClickThePageCannotTakeStaysARealClick() async throws {
        let fake = try await FakeExtension.start()
        defer { fake.stop() }
        let agent = BrowserPageAgent()
        agent.replace(with: try Self.page(on: fake.connection))
        let send = CGPoint(x: 50, y: 130)

        // The page refuses (it changed since it was read): nil, so the orchestrator clicks for real.
        let scene = Self.scene()
        let refused = Task.detached { agent.clickListedElement(at: send, privacyShieldEnabled: true, excludedAppNames: [], scene: scene) }
        try fake.answerNext(errorCode: "stale_element")
        let refusedResult = await refused.value
        XCTAssertNil(refusedResult)

        // Nothing is sent at all for a button inside a card, after a step since the page was read, under
        // another window, or once the list is gone.
        XCTAssertNil(agent.clickListedElement(at: CGPoint(x: 430, y: 130), privacyShieldEnabled: true, excludedAppNames: [], scene: Self.scene()))
        XCTAssertNil(agent.clickListedElement(at: send, privacyShieldEnabled: true, excludedAppNames: [], scene: Self.scene(lastInput: .greatestFiniteMagnitude)))
        let popup = ScreenWindow(ownerPID: getpid(), layer: 101, bounds: CGRect(x: 10, y: 120, width: 300, height: 200))
        XCTAssertNil(agent.clickListedElement(
            at: send,
            privacyShieldEnabled: true,
            excludedAppNames: [],
            scene: Self.scene(windows: [popup, ScreenWindow(ownerPID: getpid(), layer: 0, bounds: Self.browserWindow)])
        ))
        XCTAssertNil(agent.clickListedElement(at: send, privacyShieldEnabled: true, excludedAppNames: [], scene: Self.scene(front: 1)))
        // The next request the extension hears is this one, not one of those clicks.
        let inspect = Task.detached { agent.liveValue(id: 9) }
        let next = try fake.answerNext(result: ["role": "textbox", "value": "Ada"])
        XCTAssertEqual(next["method"] as? String, "inspect")
        let inspected = await inspect.value
        XCTAssertEqual(inspected, .some("Ada"))

        agent.replace(with: nil)
        XCTAssertNil(agent.clickListedElement(at: send, privacyShieldEnabled: true, excludedAppNames: [], scene: Self.scene()))
    }

    // MARK: - Helpers

    /// The page's web area on screen (1:1 zoom), inside its browser window.
    static let pageArea = CGRect(x: 0, y: 100, width: 1000, height: 700)
    static let browserWindow = CGRect(x: 0, y: 25, width: 1000, height: 775)

    /// A page with a button, a link, a text field and a clickable card holding a button.
    static func page(on connection: BrowserConnection, readAt: TimeInterval = ProcessInfo.processInfo.systemUptime) throws -> BrowserPageAgent.MergedPage {
        let json = """
        {"tab":{"id":4,"windowId":1,"url":"https://example.com/","title":"Example"},
         "window":{"id":1,"focused":true,"left":0,"top":0,"width":1000,"height":800},
         "zoom":1,"docId":"doc-12345678","url":"https://example.com/","title":"Example",
         "viewport":{"width":1000,"height":700},
         "elements":[{"id":"e1","role":"button","name":"Send","rect":[10,10,100,40]},
                     {"id":"e2","role":"link","name":"Docs","rect":[200,10,80,20]},
                     {"id":"e3","role":"textbox","name":"Name","rect":[10,80,300,30]},
                     {"id":"e4","role":"button","name":"Card","rect":[400,10,300,100],"generic":true},
                     {"id":"e5","role":"button","name":"Inner","rect":[420,20,60,30]}],
         "secureRects":[]}
        """
        let snapshot = try JSONDecoder().decode(PageSnapshot.self, from: Data(json.utf8))
        var merged = BrowserPageAgent.merge(snapshot, connection: connection, geometry: PageGeometry(area: pageArea, scale: 1), firstID: 7)
        merged.readAt = readAt
        return merged
    }

    /// The screen as a pixel click sees it: the fake browser (this test process) in front, with its window
    /// under the page. Benson is some other process here.
    static func scene(lastInput: Double = 0, front: pid_t = getpid(), windows: [ScreenWindow]? = nil) -> BrowserPageAgent.ClickScene {
        let list = windows ?? [ScreenWindow(ownerPID: getpid(), layer: 0, bounds: browserWindow)]
        return BrowserPageAgent.ClickScene(frontmostPID: front, lastInputUptime: lastInput, ownPID: 999_999) { list }
    }

    static func node(_ id: Int, x: Int, y: Int, w: Int, h: Int) -> AXNodeSnapshot {
        AXNodeSnapshot(id: id, role: "Button", title: "#\(id)", value: nil, x: x, y: y, w: w, h: h)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    /// Benson's bridge, connected through the real host to this test playing the extension.
    final class FakeExtension {
        let dir: URL
        let host: BrowserBridgeTests.HostProcess
        let bridge: BrowserBridge
        let connection: BrowserConnection

        private init(dir: URL, host: BrowserBridgeTests.HostProcess, bridge: BrowserBridge, connection: BrowserConnection) {
            self.dir = dir
            self.host = host
            self.bridge = bridge
            self.connection = connection
        }

        static func start() async throws -> FakeExtension {
            let dir = try BrowserBridgeTests.makeTempDirectory()
            let socketPath = dir.appendingPathComponent("b.sock").path
            let host = try BrowserBridgeTests.startHost(socketPath: socketPath)
            _ = try host.readMessage() // Benson not there yet
            let bridge = BrowserBridge()
            bridge.start(socketPath: socketPath, installHostManifests: false)
            _ = try host.readMessage() // Benson connected
            let hello = try host.readMessage()
            try host.send([
                "v": 1, "id": try XCTUnwrap(hello["id"] as? Int), "ok": true,
                "result": [
                    "protocol": 1,
                    "extension": ["id": BrowserBridgeProtocol.developmentExtensionID, "version": "1.0.0"],
                    "browser": ["name": "Test Browser"],
                    "methods": ["hello", "click", "type", "inspect"]
                ]
            ])
            let connection = try await BrowserBridgeTests.waitForConnection(bridge)
            return FakeExtension(dir: dir, host: host, bridge: bridge, connection: connection)
        }

        /// Reads the next request from Benson and answers it, with `result` or with the error `errorCode`.
        @discardableResult
        func answerNext(result: [String: Any] = [:], errorCode: String? = nil) throws -> [String: Any] {
            let request = try host.readMessage()
            let id = try XCTUnwrap(request["id"] as? Int)
            if let errorCode {
                try host.send(["v": 1, "id": id, "ok": false, "error": ["code": errorCode, "message": "refused"]])
            } else {
                try host.send(["v": 1, "id": id, "ok": true, "result": result])
            }
            return request
        }

        func stop() {
            bridge.stop()
            host.stop()
            try? FileManager.default.removeItem(at: dir)
        }
    }
}
