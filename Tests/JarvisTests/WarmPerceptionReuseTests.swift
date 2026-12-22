import CoreGraphics
import Foundation
import XCTest
@testable import JarvisCore

/// The first-turn speculative draft reuses the warmup capture taken at the 220 ms pause (about 20 ms
/// earlier) instead of capturing the accessibility list and the screen a second time.
final class WarmPerceptionReuseTests: XCTestCase {

    func testFreshWarmupStandsInForANewAccessibilityRead() {
        let now = Date()
        XCTAssertTrue(JarvisOrchestrator.warmPerceptionIsFresh(
            capturedAt: now.addingTimeInterval(-0.05), now: now, maxAge: 1.4,
            warmPID: 42, pid: 42, warmPrivacy: true, privacy: true
        ))
        // Too old, another app in front, or Privacy Shield toggled in between: capture again.
        XCTAssertFalse(JarvisOrchestrator.warmPerceptionIsFresh(
            capturedAt: now.addingTimeInterval(-1.5), now: now, maxAge: 1.4,
            warmPID: 42, pid: 42, warmPrivacy: true, privacy: true
        ))
        XCTAssertFalse(JarvisOrchestrator.warmPerceptionIsFresh(
            capturedAt: now, now: now, maxAge: 1.4, warmPID: 42, pid: 43, warmPrivacy: true, privacy: true
        ))
        XCTAssertFalse(JarvisOrchestrator.warmPerceptionIsFresh(
            capturedAt: now, now: now, maxAge: 1.4, warmPID: 42, pid: 42, warmPrivacy: false, privacy: true
        ))
    }

    func testWarmupScreenshotIsReusedOnlyWhileTheScreenIsUnchanged() {
        let hash: UInt64 = 0xF0F0_F0F0_1234_5678
        XCTAssertTrue(JarvisOrchestrator.warmFrameIsReusable(
            warmWindowCrop: false, windowCrop: false, warmMaxWidth: 1280, maxWidth: 1280,
            warmRetina: nil, retina: nil, warmRingHash: hash, currentRingHash: hash
        ))
        // Two bits of hash noise is the same screen; more is a changed screen.
        XCTAssertTrue(JarvisOrchestrator.warmFrameIsReusable(
            warmWindowCrop: false, windowCrop: false, warmMaxWidth: 1280, maxWidth: 1024,
            warmRetina: nil, retina: nil, warmRingHash: hash, currentRingHash: hash ^ 0b11
        ))
        XCTAssertFalse(JarvisOrchestrator.warmFrameIsReusable(
            warmWindowCrop: false, windowCrop: false, warmMaxWidth: 1280, maxWidth: 1280,
            warmRetina: nil, retina: nil, warmRingHash: hash, currentRingHash: hash ^ 0b111
        ))
        // A smaller or differently framed shot is not good enough.
        XCTAssertFalse(JarvisOrchestrator.warmFrameIsReusable(
            warmWindowCrop: false, windowCrop: false, warmMaxWidth: 1024, maxWidth: 1280,
            warmRetina: nil, retina: nil, warmRingHash: hash, currentRingHash: hash
        ))
        XCTAssertFalse(JarvisOrchestrator.warmFrameIsReusable(
            warmWindowCrop: true, windowCrop: false, warmMaxWidth: 1280, maxWidth: 1280,
            warmRetina: nil, retina: nil, warmRingHash: hash, currentRingHash: hash
        ))
        XCTAssertFalse(JarvisOrchestrator.warmFrameIsReusable(
            warmWindowCrop: false, windowCrop: false, warmMaxWidth: 1280, maxWidth: 1280,
            warmRetina: CGPoint(x: 10, y: 10), retina: CGPoint(x: 60, y: 10), warmRingHash: hash, currentRingHash: hash
        ))
        XCTAssertTrue(JarvisOrchestrator.retinaCentersMatch(CGPoint(x: 10, y: 10), CGPoint(x: 15, y: 14)))
    }
}
