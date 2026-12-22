import CoreGraphics
import Foundation
import os
import XCTest
@testable import JarvisCore

/// Smart waiting: when a step counts as settled, when a click counts as having changed nothing, and how
/// changed frames are told apart from the pointer moving or a video playing.
final class SettleDetectorTests: XCTestCase {

    private func sig(_ ms: Int, _ kind: SettleSignal.Kind) -> SettleSignal { SettleSignal(ms: ms, kind: kind) }

    // MARK: SettlePolicy

    func testNothingYetKeepsWaitingUntilTheFirstChangeWindow() {
        let d = SettlePolicy.decide(signals: [], nowMs: 50, profile: .click)
        XCTAssertEqual(d, .wait(untilMs: SettleProfile.click.firstChangeMs))
    }

    func testNoChangeWithinTheWindowIsNothingChanged() {
        let d = SettlePolicy.decide(signals: [], nowMs: SettleProfile.click.firstChangeMs, profile: .click)
        XCTAssertEqual(d, .nothingChanged(atMs: SettleProfile.click.firstChangeMs))
    }

    func testPointerAndBackgroundAndIdleFramesAreNotAnEffect() {
        let signals = [sig(10, .pointer), sig(40, .background), sig(90, .idle), sig(200, .pointer)]
        let d = SettlePolicy.decide(signals: signals, nowMs: 330, profile: .click)
        XCTAssertEqual(d, .nothingChanged(atMs: 330))
    }

    func testChangeThenQuietWindowIsSettled() {
        let signals = [sig(30, .pixels), sig(60, .accessibility)]
        XCTAssertEqual(SettlePolicy.decide(signals: signals, nowMs: 100, profile: .click), .wait(untilMs: 60 + SettleProfile.click.quietMs))
        XCTAssertEqual(SettlePolicy.decide(signals: signals, nowMs: 150, profile: .click), .settled(atMs: 150, firstChangeMs: 30))
    }

    func testIdleFrameAfterTheChangeSettlesEarly() {
        // A frame with no change one frame after the last change: no need to sit out the whole quiet window.
        let signals = [sig(30, .pixels), sig(113, .idle)]
        XCTAssertEqual(SettlePolicy.decide(signals: signals, nowMs: 115, profile: .click), .settled(atMs: 115, firstChangeMs: 30))
    }

    func testIdleFrameRightAfterAnAccessibilityEventDoesNotSettle() {
        let signals = [sig(30, .pixels), sig(100, .accessibility), sig(110, .idle)]
        let d = SettlePolicy.decide(signals: signals, nowMs: 112, profile: .click)
        XCTAssertEqual(d, .wait(untilMs: 100 + SettleProfile.click.quietMs))
    }

    func testAnAnimationIsWaitedOut() {
        // A sheet sliding in: a change every frame for 300 ms, then still.
        let signals = stride(from: 20, through: 320, by: 83).map { sig($0, .pixels) }
        XCTAssertEqual(SettlePolicy.decide(signals: signals, nowMs: 330, profile: .click), .wait(untilMs: 269 + 90))
        XCTAssertEqual(SettlePolicy.decide(signals: signals, nowMs: 360, profile: .click), .settled(atMs: 360, firstChangeMs: 20))
    }

    func testAScreenThatNeverStopsIsCapped() {
        let signals = stride(from: 20, through: 1300, by: 40).map { sig($0, .pixels) }
        let d = SettlePolicy.decide(signals: signals, nowMs: SettleProfile.click.maxMs, profile: .click)
        XCTAssertEqual(d, .capped(atMs: SettleProfile.click.maxMs, firstChangeMs: 20))
    }

    func testMinimumWaitIsKept() {
        let profile = SettleProfile(quietMs: 50, firstChangeMs: 500, maxMs: 2000, minMs: 300)
        let signals = [sig(20, .pixels)]
        XCTAssertEqual(SettlePolicy.decide(signals: signals, nowMs: 100, profile: profile), .wait(untilMs: 300))
        XCTAssertEqual(SettlePolicy.decide(signals: signals, nowMs: 300, profile: profile), .settled(atMs: 300, firstChangeMs: 20))
    }

    func testProfilesForSteps() {
        XCTAssertEqual(SettleProfile.forOp("click"), .click)
        XCTAssertEqual(SettleProfile.forOp("press"), .click)
        XCTAssertTrue(SettleProfile.forOp("click")!.judgesEffect)
        XCTAssertFalse(SettleProfile.forOp("hotkey")!.judgesEffect, "a shortcut that shows nothing is not a miss")
        XCTAssertFalse(SettleProfile.forOp("type_text")!.judgesEffect)
        XCTAssertFalse(SettleProfile.forOp("right_click")!.judgesEffect)
        XCTAssertEqual(SettleProfile.forOp("open_url"), .navigation)
        XCTAssertNil(SettleProfile.forOp("wait_ms"))
        XCTAssertNil(SettleProfile.forOp("web_search"))
    }

    // MARK: SettleChangeClassifier

    func testPointerMovingAlongItsPathIsPointer() {
        let path = [CGPoint(x: 100, y: 100), CGPoint(x: 700, y: 400)]
        // The pointer image where it started, half way, and where it ended.
        for c in [CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 250), CGPoint(x: 700, y: 400)] {
            let r = CGRect(x: c.x - 4, y: c.y - 4, width: 34, height: 34)
            XCTAssertEqual(SettleChangeClassifier.classify(rects: [r], pointerPath: path, background: []), .pointer)
        }
    }

    func testChangeAwayFromThePointerIsReal() {
        let path = [CGPoint(x: 100, y: 100), CGPoint(x: 120, y: 110)]
        let menu = CGRect(x: 120, y: 120, width: 220, height: 300)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [menu], pointerPath: path, background: []), .pixels)
        // A big change that includes the pointer is still real.
        let sheet = CGRect(x: 0, y: 0, width: 600, height: 400)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [sheet], pointerPath: path, background: []), .pixels)
    }

    func testPointerPlusRealChangeIsReal() {
        let path = [CGPoint(x: 100, y: 100)]
        let rects = [CGRect(x: 90, y: 90, width: 30, height: 30), CGRect(x: 800, y: 50, width: 40, height: 20)]
        XCTAssertEqual(SettleChangeClassifier.classify(rects: rects, pointerPath: path, background: []), .pixels)
    }

    func testChangesInsideAlreadyMovingRegionsAreBackground() {
        let video = CGRect(x: 200, y: 200, width: 640, height: 360)
        let frame = CGRect(x: 210, y: 210, width: 600, height: 300)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [frame], pointerPath: [CGPoint(x: 5, y: 5)], background: [video]), .background)
        let outside = CGRect(x: 900, y: 200, width: 100, height: 40)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [frame, outside], pointerPath: [CGPoint(x: 5, y: 5)], background: [video]), .pixels)
    }

    func testChangesOutsideTheAppsWindowsAreBackground() {
        let window = CGRect(x: 100, y: 100, width: 800, height: 600)
        let path = [CGPoint(x: 300, y: 300)]
        // Another app's terminal output on the right of the screen.
        let terminal = CGRect(x: 1100, y: 200, width: 300, height: 40)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [terminal], pointerPath: path, background: [], focus: [window]), .background)
        // Inside the window.
        let inside = CGRect(x: 500, y: 400, width: 100, height: 30)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [inside], pointerPath: path, background: [], focus: [window]), .pixels)
        // Just outside the window but next to where the pointer acted (a popover edge).
        let popover = CGRect(x: 920, y: 280, width: 60, height: 40)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [popover], pointerPath: [CGPoint(x: 880, y: 300)], background: [], focus: [window]), .pixels)
        // No windows known: the whole screen counts.
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [terminal], pointerPath: path, background: [], focus: []), .pixels)
    }

    func testABlinkingCaretIsNotAChange() {
        let caret = CGRect(x: 300, y: 200, width: 2, height: 17)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [caret], pointerPath: [CGPoint(x: 800, y: 600)], background: []), .background)
        let glyphs = CGRect(x: 300, y: 200, width: 60, height: 17)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [glyphs], pointerPath: [CGPoint(x: 800, y: 600)], background: []), .pixels)
    }

    func testUnknownRectsCountAsAChange() {
        XCTAssertEqual(SettleChangeClassifier.classify(rects: nil, pointerPath: [.zero], background: []), .pixels)
        XCTAssertEqual(SettleChangeClassifier.classify(rects: [], pointerPath: [.zero], background: []), .idle)
    }

    func testMovingRegionsMergeNearbyChangesAndSkipThePointer() {
        let pointer = CGPoint(x: 1000, y: 700)
        let frames: [[CGRect]] = [
            [CGRect(x: 100, y: 100, width: 50, height: 50), CGRect(x: 990, y: 690, width: 30, height: 30)],
            [CGRect(x: 160, y: 100, width: 50, height: 50)],
            [CGRect(x: 100, y: 100, width: 50, height: 50)],
            [CGRect(x: 120, y: 110, width: 50, height: 30)]
        ]
        let regions = SettleChangeClassifier.movingRegions(frames, pointerPath: [pointer])
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions.first, CGRect(x: 100, y: 100, width: 110, height: 50))
    }

    func testARegionThatChangedOnceIsNotMoving() {
        // A list that filled in once before the step is not a video: changes there still count after it.
        let frames: [[CGRect]] = [
            [CGRect(x: 300, y: 200, width: 400, height: 300)],
            [CGRect(x: 1200, y: 40, width: 200, height: 120)],
            [CGRect(x: 1200, y: 40, width: 200, height: 120)],
            [CGRect(x: 1200, y: 40, width: 200, height: 120)],
            [CGRect(x: 1200, y: 40, width: 200, height: 120)]
        ]
        let regions = SettleChangeClassifier.movingRegions(frames, pointerPath: [.zero])
        XCTAssertEqual(regions, [CGRect(x: 1200, y: 40, width: 200, height: 120)])
    }

    // MARK: Batch rules after a click that changed nothing

    func testStopsTheBatchAfterAClickThatChangedNothing() {
        XCTAssertTrue(BatchExecutionPolicy.shouldStopAfterNoEffect(nextOp: "click", focusIsTextInput: false))
        XCTAssertTrue(BatchExecutionPolicy.shouldStopAfterNoEffect(nextOp: "press", focusIsTextInput: true))
        XCTAssertTrue(BatchExecutionPolicy.shouldStopAfterNoEffect(nextOp: "wait_for", focusIsTextInput: false))
        XCTAssertTrue(BatchExecutionPolicy.shouldStopAfterNoEffect(nextOp: "type_text", focusIsTextInput: false))
    }

    func testTypingIntoAFocusedFieldStillGoesAhead() {
        XCTAssertFalse(BatchExecutionPolicy.shouldStopAfterNoEffect(nextOp: "type_text", focusIsTextInput: true))
        XCTAssertFalse(BatchExecutionPolicy.shouldStopAfterNoEffect(nextOp: "key", focusIsTextInput: true))
    }

    func testStepsThatDoNotTouchTheScreenGoAhead() {
        for op in ["web_search", "fetch_url", "clipboard_set", "read_text", "wait_ms", "zoom"] {
            XCTAssertFalse(BatchExecutionPolicy.shouldStopAfterNoEffect(nextOp: op, focusIsTextInput: false), op)
        }
    }

    func testNoEffectWording() {
        XCTAssertEqual(BatchExecutionPolicy.noEffectDetail(withinMs: 320), "nothing changed on screen or in accessibility within 320 ms")
        XCTAssertTrue(BatchExecutionPolicy.noEffectStopNote.hasPrefix("ERR click:"))
        XCTAssertFalse(BatchExecutionPolicy.noEffectStopNote.contains("\u{2014}"))
        XCTAssertEqual(BatchExecutionPolicy.effectJudgedOps, ["click", "double_click", "ocr_click", "press", "ax_press"])
    }

    // MARK: Setting and log

    func testSmartWaitingIsOnByDefault() {
        let key = SmartWaiting.defaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(SmartWaiting.isOn)
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertFalse(SmartWaiting.isOn)
    }

    func testThereIsNoVisibleSetting() {
        XCTAssertFalse(SettingsIndex.all.contains { $0.id.lowercased().contains("smartwaiting") })
        XCTAssertFalse(SettingsIndex.all.contains { $0.title.lowercased().contains("smart waiting") })
    }

    func testWaitsAreRecordedPerTurnAndSummarized() throws {
        let clock = OSAllocatedUnfairLock(initialState: 100.0)
        let recorder = StageTimingRecorder(now: { clock.withLock { $0 } })
        recorder.beginTurn(source: "typed", wordCount: 3)
        recorder.mark(.dispatch)
        recorder.noteWait(StepWaitTiming(op: "click", how: "settle", phase: "step", ms: 140, outcome: "settled", firstChangeMs: 35))
        recorder.noteWait(StepWaitTiming(op: "key", how: "fixed", phase: "step", ms: 65))
        clock.withLock { $0 += 1 }
        let turn = try XCTUnwrap(recorder.finishTurn())
        XCTAssertEqual(turn.waits?.count, 2)
        XCTAssertEqual(turn.waits?.first?.firstChangeMs, 35)
        XCTAssertTrue(StageTimingRecorder.summaryLine(turn).contains("waits 205 ms over 2"))
        let data = try JSONEncoder().encode(turn)
        let back = try JSONDecoder().decode(VoiceTurnTiming.self, from: data)
        XCTAssertEqual(back.waits, turn.waits)
    }

    func testOldLogLinesWithoutWaitsStillDecode() throws {
        let line = #"{"id":1,"endedSpeakingAt":0,"source":"typed","wordCount":2,"doneMs":900}"#
        let t = try JSONDecoder().decode(VoiceTurnTiming.self, from: Data(line.utf8))
        XCTAssertNil(t.waits)
        XCTAssertFalse(StageTimingRecorder.summaryLine(t).contains("waits"))
    }

    func testWaitsOutsideATurnAreIgnored() {
        let recorder = StageTimingRecorder()
        recorder.noteWait(StepWaitTiming(op: "click", how: "settle", phase: "step", ms: 100))
        XCTAssertNil(recorder.finishTurn())
    }

    // MARK: Input clock

    func testInputClockOnlyMovesForward() {
        let now = ProcessInfo.processInfo.systemUptime
        InputClock.noteInput(at: now)
        InputClock.noteInput(at: now - 5)
        XCTAssertGreaterThanOrEqual(InputClock.lastInputUptime, now)
    }
}
