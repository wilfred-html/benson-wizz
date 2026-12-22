import AppKit
import XCTest
@testable import JarvisCore

@MainActor
final class BensonMarkTests: XCTestCase {
    func testEachStateHasItsLook() {
        func look(_ phase: JarvisPhase, recording: Bool = false, error: Bool = false, paused: Bool = false) -> (BensonMark.Palette, BensonMark.Motion) {
            let look = BensonMark.look(phase: phase, isRecording: recording, isError: error, isPaused: paused)
            return (look.palette, look.motion)
        }
        XCTAssertTrue(look(.listening) == (.blue, .voice))
        XCTAssertTrue(look(.thinking) == (.blue, .breathing))
        XCTAssertTrue(look(.acting) == (.blue, .tapping))
        XCTAssertTrue(look(.confirming) == (.amber, .pulsing))
        XCTAssertTrue(look(.sleeping) == (.blue, .still))
        XCTAssertTrue(look(.acting, paused: true) == (.amber, .still))
        XCTAssertTrue(look(.acting, error: true) == (.red, .still))
        XCTAssertTrue(look(.sleeping, recording: true) == (.red, .breathing))
    }

    /// Only a mark that moves has animations, and only a listening one follows the voice.
    func testAStillMarkHasNoAnimations() throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let mark = BensonMarkView(size: 30, showsPointer: true)
        window.contentView?.addSubview(mark)
        defer { VoiceMeterState.shared.update(0) }

        let disc = try XCTUnwrap(mark.layer?.sublayers?.first)
        let moving = { (disc.sublayers ?? []).filter { $0.animation(forKey: "motion") != nil }.count }
        let innerRing = try XCTUnwrap(disc.sublayers?[2])

        for (motion, layers) in [(BensonMark.Motion.breathing, 3), (.pulsing, 3), (.tapping, 1), (.still, 0), (.voice, 0)] {
            mark.show(.blue, motion: motion)
            XCTAssertEqual(moving(), layers, "\(motion)")
        }
        VoiceMeterState.shared.update(0)
        XCTAssertEqual(innerRing.transform.m11, 0.65, accuracy: 0.001)
        VoiceMeterState.shared.update(1)
        XCTAssertEqual(innerRing.transform.m11, 1.4, accuracy: 0.001)
        mark.show(.blue, motion: .still)
        VoiceMeterState.shared.update(0.5)
        XCTAssertEqual(innerRing.transform.m11, 1, accuracy: 0.001)
    }

    func testAFadedMarkFadesAsOnePicture() throws {
        let mark = BensonMarkView(size: 30, showsPointer: true)
        mark.show(.amber, motion: .still, strength: 0.75)
        let disc = try XCTUnwrap(mark.layer?.sublayers?.first)
        XCTAssertEqual(disc.opacity, 0.75)
        XCTAssertTrue(disc.allowsGroupOpacity)
        XCTAssertTrue((disc.sublayers ?? []).allSatisfy { $0.opacity == 1 })
        mark.show(.blue, motion: .still)
        XCTAssertEqual(disc.opacity, 1)
    }

    func testMenuBarImageIsATemplate() {
        XCTAssertTrue(BensonMark.menuBarImage.isTemplate)
        XCTAssertEqual(BensonMark.menuBarImage.size, NSSize(width: 18, height: 18))
    }
}
