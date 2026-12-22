import CoreGraphics
import XCTest
@testable import JarvisCore

/// Putting windows side by side: what counts as done is where the window ended up. Nothing here moves a real window;
/// `FakeWindow` behaves like the ones that caused trouble.
@MainActor
final class WindowArrangerTests: XCTestCase {

    /// A 13-inch screen without its menu bar and Dock.
    private let area = CGRect(x: 0, y: 33, width: 1512, height: 868)
    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)

    func testAnOrdinaryWindowGoesWhereItWasSent() async {
        for (layout, wanted) in [(WindowArranger.Layout.left, CGRect(x: 0, y: 33, width: 756, height: 868)),
                                 (.right, CGRect(x: 756, y: 33, width: 756, height: 868)), (.maximize, area)] {
            let window = FakeWindow(CGRect(x: 200, y: 150, width: 900, height: 600), area: area)
            let outcome = await WindowArranger.run(layout, on: window)
            XCTAssertEqual(outcome, .arranged(leftFullScreen: false), "\(layout)")
            XCTAssertEqual(window.frame, wanted)
            XCTAssertEqual(window.log, ["place"])
        }
    }

    /// What went wrong on 22 December: every move was accepted, and nothing moved, because the browser was full screen.
    func testAFullScreenWindowLeavesFullScreenBeforeItMoves() async {
        let window = FakeWindow(screen, area: area)
        window.fullScreen = .leavesAfter(polls: 9)
        let outcome = await WindowArranger.run(.left, on: window)
        XCTAssertEqual(outcome, .arranged(leftFullScreen: true))
        XCTAssertEqual(window.log, ["leave", "place"])
        XCTAssertEqual(window.frame, CGRect(x: 0, y: 33, width: 756, height: 868))
        XCTAssertTrue(outcome.detail(.left, app: "Brave Browser").contains("out of full screen"))
    }

    func testItAsksAgainWhenTheFirstRequestToLeaveWasIgnored() async {
        let window = FakeWindow(screen, area: area)
        window.fullScreen = .leavesAfter(polls: 4)
        window.ignoresLeaving = 1
        let outcome = await WindowArranger.run(.right, on: window)
        XCTAssertEqual(outcome, .arranged(leftFullScreen: true))
        XCTAssertEqual(window.log, ["leave", "leave", "place"])
    }

    func testAWindowThatStaysFullScreenIsReportedAndNotMoved() async {
        let window = FakeWindow(screen, area: area)
        window.fullScreen = .never
        let outcome = await WindowArranger.run(.left, on: window)
        XCTAssertEqual(outcome, .stillFullScreen)
        XCTAssertFalse(outcome.worked)
        XCTAssertFalse(window.log.contains("place"))
        XCTAssertLessThan(window.waited, 5)
        XCTAssertEqual(outcome.reply(app: "Keynote"), "I couldn't get Keynote out of full screen.")
    }

    func testAWindowThatIgnoresTheMoveIsNeverReportedAsDone() async {
        let window = FakeWindow(CGRect(x: 200, y: 150, width: 900, height: 600), area: area)
        window.obeys = false
        let outcome = await WindowArranger.run(.left, on: window)
        XCTAssertEqual(outcome, .didNotMove(CGRect(x: 200, y: 150, width: 900, height: 600)))
        XCTAssertFalse(outcome.worked)
        XCTAssertEqual(window.log, ["place", "place", "system"])
    }

    func testTheMacsOwnTilingIsTriedLast() async {
        let window = FakeWindow(CGRect(x: 200, y: 150, width: 900, height: 600), area: area)
        window.obeys = false
        // With macOS's margins between tiles.
        window.system = { $0.insetBy(dx: 8, dy: 8) }
        let outcome = await WindowArranger.run(.right, on: window)
        XCTAssertEqual(outcome, .arranged(leftFullScreen: false))
        XCTAssertEqual(window.log.last, "system")
    }

    func testAWindowThatIsPutBackOnceIsMovedAgain() async {
        let window = FakeWindow(CGRect(x: 200, y: 150, width: 900, height: 600), area: area)
        window.putsBack = 1
        let outcome = await WindowArranger.run(.left, on: window)
        XCTAssertEqual(outcome, .arranged(leftFullScreen: false))
        XCTAssertEqual(window.log, ["place", "place"])
    }

    /// Slack, Spotify and others don't go below a width: on the right they stay on the screen.
    func testAWindowWithASmallestWidthStaysOnTheScreen() async {
        for layout in [WindowArranger.Layout.left, .right] {
            let window = FakeWindow(CGRect(x: 100, y: 100, width: 1200, height: 700), area: area)
            window.smallest = CGSize(width: 940, height: 560)
            let outcome = await WindowArranger.run(layout, on: window)
            let x: CGFloat = layout == .left ? 0 : 1512 - 940
            XCTAssertEqual(outcome, .ownSize(CGRect(x: x, y: 33, width: 940, height: 868)), "\(layout)")
            XCTAssertTrue(outcome.worked)
            XCTAssertTrue(outcome.detail(layout, app: "Slack").contains("940x868"))
        }
    }

    /// System Settings and Calculator don't grow.
    func testAWindowThatCantGrowStillGoesToItsSide() async {
        for (layout, x) in [(WindowArranger.Layout.left, CGFloat(0)), (.right, 756)] {
            let window = FakeWindow(CGRect(x: 400, y: 200, width: 715, height: 600), area: area)
            window.largest = CGSize(width: 715, height: 868)
            let outcome = await WindowArranger.run(layout, on: window)
            XCTAssertTrue(outcome.worked, "\(layout)")
            XCTAssertEqual(window.frame.minX, x)
        }
    }

    /// A terminal's size is a whole number of characters.
    func testATerminalsRoundedSizeCounts() async {
        let window = FakeWindow(CGRect(x: 100, y: 100, width: 800, height: 500), area: area)
        window.step = CGSize(width: 7, height: 16)
        let outcome = await WindowArranger.run(.left, on: window)
        XCTAssertEqual(outcome, .arranged(leftFullScreen: false))
    }

    func testAnAppWithoutAWindow() async {
        let window = FakeWindow(.zero, area: area)
        window.exists = false
        let outcome = await WindowArranger.run(.left, on: window)
        XCTAssertEqual(outcome, .noWindow)
        XCTAssertEqual(outcome.detail(.left, app: "Mail"), "Mail has no window to arrange")
    }

    func testStopEndsIt() async {
        let window = FakeWindow(screen, area: area)
        window.fullScreen = .leavesAfter(polls: 20)
        window.stopsAfter = 0.5
        let outcome = await WindowArranger.run(.left, on: window)
        XCTAssertEqual(outcome, .interrupted)
        XCTAssertFalse(window.log.contains("place"))
    }

    // MARK: - The names

    func testTheSideMayBeWrittenInAnyUsualWay() {
        for said in ["left", "Left half", "left_half", "tile left", " LEFT "] { XCTAssertEqual(WindowArranger.Layout(said), .left, said) }
        for said in ["right", "right_half", "snap right"] { XCTAssertEqual(WindowArranger.Layout(said), .right, said) }
        for said in ["maximize", "maximise", "full", "fill"] { XCTAssertEqual(WindowArranger.Layout(said), .maximize, said) }
        for said in ["", "Slack", "top", "desktop", "leftover"] { XCTAssertNil(WindowArranger.Layout(said), said) }
    }

    func testAWindowIsFoundByItsTitleOrItsApp() {
        func window(_ app: String, _ title: String) -> NativeOSTools.WindowSummary {
            .init(windowID: 1, pid: 1, appName: app, bundleID: "", title: title, bounds: area)
        }
        let open = [window("Brave Browser", "Lo-fi mix - YouTube"), window("Slack", "general - Kenvero"), window("Preview", "Invoice 12.pdf")]
        XCTAssertEqual(NativeOSTools.bestWindow(matching: "YouTube", in: open)?.appName, "Brave Browser")
        XCTAssertEqual(NativeOSTools.bestWindow(matching: "the invoice", in: open)?.appName, nil)
        XCTAssertEqual(NativeOSTools.bestWindow(matching: "invoice", in: open)?.appName, "Preview")
        XCTAssertEqual(NativeOSTools.bestWindow(matching: "slack", in: open)?.appName, "Slack")
        XCTAssertNil(NativeOSTools.bestWindow(matching: "Figma", in: open))
        XCTAssertNil(NativeOSTools.bestWindow(matching: " ", in: open))
    }

    // MARK: - Safety

    /// Naming an app opens it, so what can't be opened can't be arranged either.
    func testArrangingAnAppFollowsTheRulesForOpeningIt() {
        func risk(_ target: String?, web: Bool = false, layout: String? = "left") -> SafetyRisk? {
            SafetyGate.evaluateRisk(for: ActionStep(op: "arrange_window", target: target, layout: layout), webTainted: web)
        }
        for target in [nil, "", "Slack", "Brave Browser", "YouTube", "Desktop", "my desktop", "Benson"] {
            XCTAssertNil(risk(target), target ?? "none")
        }
        XCTAssertNil(risk("right", layout: nil))
        XCTAssertEqual(risk("1Password")?.hardBlocked, true)
        XCTAssertEqual(risk("Keychain Access")?.hardBlocked, true)
        XCTAssertEqual(risk("../../evil.app")?.hardBlocked, true)
        XCTAssertEqual(risk("Terminal", web: true)?.hardBlocked, false)
    }

    // MARK: - Skills

    func testASkillKeepsTheAppAndTheSide() {
        func step(_ action: ActionStep, app: String?) -> SemanticStep? {
            var context = SkillStepBuilder.Context()
            context.app = app
            guard case .step(let step) = SkillStepBuilder.build(action, context: context) else { return nil }
            return step
        }
        let slack = step(ActionStep(op: "arrange_window", target: "slack", layout: "right"), app: "Slack")
        XCTAssertEqual(slack?.app, "Slack")
        XCTAssertEqual(slack?.layout, "right")
        XCTAssertNil(slack?.target)
        // The page was named, the browser is what moved.
        let page = step(ActionStep(op: "arrange_window", target: "YouTube", layout: "left"), app: "Brave Browser")
        XCTAssertEqual(page?.app, "Brave Browser")
        // Said without a layout.
        XCTAssertEqual(step(ActionStep(op: "arrange_window", target: "left"), app: "Notes")?.layout, "left")
        XCTAssertEqual(step(ActionStep(op: "arrange_window", target: "Notes"), app: "Notes")?.layout, "maximize")
        let desktop = step(ActionStep(op: "arrange_window", target: "my desktop", layout: "right"), app: "Desktop")
        XCTAssertNil(desktop?.app)
        XCTAssertEqual(desktop?.target, "Desktop")
        XCTAssertEqual(desktop.map(SkillText.describe), "Show the desktop on the right")
    }
}

@MainActor
private final class FakeWindow: WindowActing {
    enum FullScreen { case no, leavesAfter(polls: Int), never }

    private(set) var frame: CGRect
    private let area: CGRect
    var exists = true
    var fullScreen = FullScreen.no
    var ignoresLeaving = 0
    var obeys = true
    var putsBack = 0
    var smallest = CGSize.zero
    var largest = CGSize(width: 10_000, height: 10_000)
    var step = CGSize(width: 1, height: 1)
    var system: ((CGRect) -> CGRect)?
    var stopsAfter = Double.infinity
    private(set) var log: [String] = []
    private(set) var waited = 0.0
    private var leaving = false
    private var pollsSinceLeaving = 0
    private var before: CGRect?

    init(_ frame: CGRect, area: CGRect) {
        self.frame = frame
        self.area = area
    }

    func state() async -> WindowArranger.WindowState? {
        guard exists else { return nil }
        var isFull = true
        switch fullScreen {
        case .no: isFull = false
        case .never: break
        case .leavesAfter(let polls):
            if leaving { pollsSinceLeaving += 1 }
            if pollsSinceLeaving > polls { isFull = false }
        }
        return .init(frame: frame, isFullScreen: isFull)
    }

    func leaveFullScreen() async -> Bool {
        log.append("leave")
        if ignoresLeaving > 0 { ignoresLeaving -= 1 } else { leaving = true }
        return true
    }

    func visibleArea() async -> CGRect { area }

    func place(_ wanted: CGRect) async {
        log.append("place")
        guard obeys else { return }
        let was = frame
        let width = min(largest.width, max(smallest.width, (wanted.width / step.width).rounded(.down) * step.width))
        let height = min(largest.height, max(smallest.height, (wanted.height / step.height).rounded(.down) * step.height))
        frame = CGRect(origin: wanted.origin, size: CGSize(width: width, height: height))
        if putsBack > 0 { putsBack -= 1; before = was }
    }

    func tileWithSystem(_ layout: WindowArranger.Layout) async {
        log.append("system")
        if let system { frame = system(layout.frame(in: area)) }
    }

    func isInterrupted() -> Bool { waited >= stopsAfter }

    func pause(seconds: Double) async {
        waited += seconds
        if let was = before { frame = was; before = nil }
    }
}
