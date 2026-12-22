import CoreGraphics
import XCTest
@testable import JarvisCore

/// "Switch back to my desktop": the words, the state check and the choice of method. Nothing here switches a Space,
/// presses a key or moves a window; `FakeDesktop` stands in for the Mac.
final class DesktopCommandTests: XCTestCase {

    // MARK: - The words

    func testPhrasesThatMeanTheDesktop() {
        for said in [
            "Switch back to my desktop.", "switch to my desktop", "Go back to my desktop", "go to the desktop",
            "Take me to my desktop.", "take me back to the desktop please", "Show my desktop", "show me the desktop",
            "show desktop", "Can you switch back to my desktop?", "okay now go back to my desktop", "Back to my desktop.",
            "Minimise everything.", "minimize everything", "Minimize all windows", "hide all my windows",
            "please minimise all the windows for me", "Get me back to my desktop right now", "Go to desk top"
        ] {
            XCTAssertTrue(DesktopCommand.matches(said), said)
        }
    }

    func testPhrasesThatMeanSomethingElse() {
        for said in [
            "Open the Claude desktop app", "switch to Claude desktop", "go to the Claude desktop app", "open GitHub Desktop",
            "switch to GitHub Desktop", "go to Docker Desktop", "open my desktop folder", "show my desktop folder",
            "go to the desktop folder", "switch to the desktop site", "show the desktop version", "request desktop site",
            "show me the files on my desktop", "what's on my desktop", "save it to my desktop", "move this to my desktop",
            "put the file on my desktop", "switch to desktop 2", "go to desktop two", "take a screenshot of my desktop",
            "clean up my desktop", "change my desktop background", "show my desktop wallpaper", "minimise this window",
            "minimise the window", "hide the sidebar", "hide this app", "minimize Safari", "desktop", "my desktop",
            "remote desktop", "go to Microsoft Remote Desktop", "search for a desktop", "don't go to my desktop",
            "how do I go to my desktop", "go to my desktop and open the first file"
        ] {
            XCTAssertFalse(DesktopCommand.matches(said), said)
        }
    }

    func testAModelNamingTheDesktopAsAnApp() {
        for name in ["Desktop", "desktop", "my desktop", "The Desktop", "Show Desktop"] {
            XCTAssertTrue(DesktopCommand.isDesktopTarget(name), name)
        }
        for name in ["GitHub Desktop", "Claude", "Docker Desktop", "Finder", "~/Desktop", "Microsoft Remote Desktop"] {
            XCTAssertFalse(DesktopCommand.isDesktopTarget(name), name)
        }
    }

    func testItCommitsWithoutTheCloudPass() {
        XCTAssertTrue(WakeAndSTTManager.shouldSkipCloudRefine(for: "Switch back to my desktop."))
        XCTAssertFalse(WakeAndSTTManager.shouldSkipCloudRefine(for: "Open the file on my desktop."))
    }

    // MARK: - The choice of method

    func testMethodsFromAFullScreenSpaceNeverStartWithShowDesktop() {
        let methods = DesktopCommand.methods(from: .init(inFullScreenSpace: true, covered: 1))
        XCTAssertEqual(methods, [.finder, .finderWindow, .leaveFullScreen])
        XCTAssertFalse(methods.contains(.showDesktop), "Show Desktop does nothing in a full-screen Space")
    }

    func testMethodsOnAnOrdinaryDesktop() {
        XCTAssertEqual(DesktopCommand.methods(from: .init(inFullScreenSpace: false, covered: 0.8)), [.showDesktop, .hideApps])
        XCTAssertEqual(DesktopCommand.methods(from: .init(inFullScreenSpace: false, covered: nil)), [.showDesktop, .hideApps])
        XCTAssertEqual(DesktopCommand.methods(from: .init(inFullScreenSpace: false, covered: 0.01)), [],
                       "Show Desktop is a switch: on a bare desktop it would bring the windows back")
    }

    // MARK: - The state check

    func testLeavingAFullScreenSpaceIsJudgedByTheSpace() {
        let before = DesktopCommand.ScreenState(inFullScreenSpace: true, covered: 1, picture: 0b1010)
        XCTAssertTrue(DesktopCommand.succeeded(from: before, now: .init(inFullScreenSpace: false, covered: 0.9)))
        // A page that keeps moving, or a wholly different picture, is not a change of Space.
        XCTAssertFalse(DesktopCommand.succeeded(from: before, now: .init(inFullScreenSpace: true, covered: 1, picture: ~0b1010)))
    }

    func testUncoveringTheDesktopIsJudgedByTheWindows() {
        let before = DesktopCommand.ScreenState(inFullScreenSpace: false, covered: 0.9, picture: 0b1010)
        XCTAssertTrue(DesktopCommand.succeeded(from: before, now: .init(inFullScreenSpace: false, covered: 0)))
        XCTAssertTrue(DesktopCommand.succeeded(from: before, now: .init(inFullScreenSpace: false, covered: 0.2)))
        XCTAssertFalse(DesktopCommand.succeeded(from: before, now: .init(inFullScreenSpace: false, covered: 0.9, picture: 0b1011)))
        XCTAssertFalse(DesktopCommand.succeeded(from: before, now: before))
    }

    // MARK: - Trying the next method

    @MainActor
    func testTheFirstMethodFailsAndTheSecondWorks() async {
        let mac = FakeDesktop(.init(inFullScreenSpace: true, covered: 1), works: [.finderWindow: .init(inFullScreenSpace: false, covered: 0.4)])
        let outcome = await DesktopCommand.run(on: mac)
        XCTAssertEqual(outcome, .done(.finderWindow))
        XCTAssertEqual(mac.tried, [.finder, .finderWindow])
        XCTAssertTrue(outcome.reply.isEmpty, "Nothing to say when it worked")
    }

    @MainActor
    func testAMethodThatCannotBeTriedIsSkippedWithoutWaiting() async {
        let mac = FakeDesktop(.init(inFullScreenSpace: true), works: [.finderWindow: .init(inFullScreenSpace: false)], unavailable: [.finder])
        let outcome = await DesktopCommand.run(on: mac)
        XCTAssertEqual(outcome, .done(.finderWindow))
        XCTAssertEqual(mac.waited, 0, accuracy: 0.001)
    }

    @MainActor
    func testWhenNothingWorksItSaysSo() async {
        let mac = FakeDesktop(.init(inFullScreenSpace: true, covered: 1), works: [:])
        let outcome = await DesktopCommand.run(on: mac)
        XCTAssertEqual(outcome, .failed(stillFullScreen: true))
        XCTAssertEqual(mac.tried, [.finder, .finderWindow, .leaveFullScreen])
        XCTAssertFalse(outcome.worked)
        XCTAssertEqual(outcome.reply, "I couldn't get out of the full-screen app.")
    }

    @MainActor
    func testABareDesktopIsLeftAlone() async {
        let mac = FakeDesktop(.init(inFullScreenSpace: false, covered: 0), works: [:])
        let outcome = await DesktopCommand.run(on: mac)
        XCTAssertEqual(outcome, .alreadyThere)
        XCTAssertTrue(mac.tried.isEmpty)
    }

    // MARK: - Reading the Space

    func testTheWindowServersListNamesTheSpaceInFront() {
        func display(_ id: String, _ type: Int) -> [String: Any] {
            ["Display Identifier": id, "Current Space": ["type": NSNumber(value: type)], "Spaces": []]
        }
        XCTAssertEqual(SpaceProbe.isFullScreen(displays: [display("A", 0), display("B", 4)], activeDisplay: "B"), true)
        XCTAssertEqual(SpaceProbe.isFullScreen(displays: [display("A", 0), display("B", 4)], activeDisplay: "A"), false)
        XCTAssertEqual(SpaceProbe.isFullScreen(displays: [display("Main", 4)], activeDisplay: "A"), true, "One set of Spaces for all displays")
        XCTAssertNil(SpaceProbe.isFullScreen(displays: [display("A", 0), display("B", 4)], activeDisplay: nil))
        XCTAssertNil(SpaceProbe.isFullScreen(displays: [], activeDisplay: "A"))
    }

    func testThePublicSignsOfAFullScreenSpace() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let icons = SpaceProbe.Window(pid: 1, layer: Int(CGWindowLevelForKey(.desktopIconWindow)), frame: screen, isFinder: true)
        let page = SpaceProbe.Window(pid: 2, layer: 0, frame: screen)
        let maximised = SpaceProbe.Window(pid: 2, layer: 0, frame: CGRect(x: 0, y: 25, width: 1440, height: 875))
        XCTAssertTrue(SpaceProbe.looksFullScreen(windows: [page], screen: screen))
        XCTAssertFalse(SpaceProbe.looksFullScreen(windows: [maximised, icons], screen: screen), "A maximised window on a desktop")
        XCTAssertFalse(SpaceProbe.looksFullScreen(windows: [icons], screen: screen))
        XCTAssertFalse(SpaceProbe.looksFullScreen(windows: [], screen: screen))
    }

    func testCoveredShareCountsOrdinaryWindowsOnce() throws {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let left = SpaceProbe.Window(pid: 1, layer: 0, frame: CGRect(x: 0, y: 0, width: 500, height: 1000))
        let menuBar = SpaceProbe.Window(pid: 2, layer: 25, frame: screen)
        XCTAssertEqual(try XCTUnwrap(SpaceProbe.coveredShare(windows: [left, left, menuBar], screen: screen)), 0.5, accuracy: 0.01)
        XCTAssertEqual(SpaceProbe.coveredShare(windows: [], screen: screen), 0)
        XCTAssertNil(SpaceProbe.coveredShare(windows: [left], screen: .zero))
    }
}

@MainActor
private final class FakeDesktop: DesktopActing {
    private var now: DesktopCommand.ScreenState
    private let works: [DesktopCommand.Method: DesktopCommand.ScreenState]
    private let unavailable: Set<DesktopCommand.Method>
    private(set) var tried: [DesktopCommand.Method] = []
    private(set) var waited = 0.0

    init(_ now: DesktopCommand.ScreenState, works: [DesktopCommand.Method: DesktopCommand.ScreenState], unavailable: Set<DesktopCommand.Method> = []) {
        self.now = now
        self.works = works
        self.unavailable = unavailable
    }

    func state() async -> DesktopCommand.ScreenState { now }
    func perform(_ method: DesktopCommand.Method) async -> Bool {
        guard !unavailable.contains(method) else { return false }
        tried.append(method)
        if let after = works[method] { now = after }
        return true
    }
    func pause(seconds: Double) async { waited += seconds }
}
