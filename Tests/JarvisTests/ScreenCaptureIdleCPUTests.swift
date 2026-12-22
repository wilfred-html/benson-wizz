import Darwin
import Foundation
import XCTest
@testable import JarvisCore

/// Where the live screen stream runs (`ScreenCaptureResidency`), and what it costs while Benson is idle.
final class ScreenCaptureIdleCPUTests: XCTestCase {

    func testDormantStopsAtOnceAndIdleStaysWarmAtMostThirtySeconds() {
        XCTAssertEqual(ScreenCaptureResidency.decide(isSessionAwake: false, phase: .sleeping, hasRunningTask: false), .stopNow)
        XCTAssertEqual(ScreenCaptureResidency.decide(isSessionAwake: false, phase: .error, hasRunningTask: false), .stopNow)
        XCTAssertEqual(ScreenCaptureResidency.decide(isSessionAwake: true, phase: .sleeping, hasRunningTask: false), .warmFor(seconds: 30))
        XCTAssertLessThanOrEqual(ScreenCaptureResidency.warmSeconds, 30)
        for phase in [JarvisPhase.listening, .thinking, .acting, .confirming] {
            XCTAssertEqual(ScreenCaptureResidency.decide(isSessionAwake: true, phase: phase, hasRunningTask: false), .run)
            // A typed command while dormant still gets the stream.
            XCTAssertEqual(ScreenCaptureResidency.decide(isSessionAwake: false, phase: phase, hasRunningTask: false), .run)
        }
        XCTAssertEqual(ScreenCaptureResidency.decide(isSessionAwake: false, phase: .sleeping, hasRunningTask: true), .run)
    }

    /// Measures this process's CPU while the live stream runs on the real screen, the way the stream behaved while
    /// Benson was dormant before (frames handled and changed frames prepared with OCR for up to five minutes), the
    /// warm idle window now (frames, no background OCR, at most 30 s and only while the session is awake), and
    /// dormant now (stopped). Opt-in, needs Screen Recording for the process that runs the tests:
    ///
    ///     BENSON_MEASURE_IDLE_CPU=30 swift test --filter ScreenCaptureIdleCPUTests
    func testIdleCPUOfTheLiveScreenStream() async throws {
        guard let raw = ProcessInfo.processInfo.environment["BENSON_MEASURE_IDLE_CPU"], let seconds = Double(raw), seconds > 0 else {
            throw XCTSkip("Set BENSON_MEASURE_IDLE_CPU=<seconds per phase> to measure")
        }
        let engine = ScreenVisionEngine.shared
        guard engine.hasScreenRecordingPermission() else { throw XCTSkip("No Screen Recording permission") }

        let frames = FrameCounter()
        let listener = engine.addFrameListener { change in frames.note(change) }
        defer { engine.removeFrameListener(listener) }

        func cpuSeconds() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
                + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        }
        func measure(_ label: String) async -> String {
            frames.reset()
            let cpuBefore = cpuSeconds()
            let began = Date()
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            let wall = Date().timeIntervalSince(began)
            let cpu = cpuSeconds() - cpuBefore
            let (all, changed) = frames.counts()
            return String(format: "%@: %.2f%% CPU (%.2f s over %.0f s), %d frames, %d changed", label,
                          100 * cpu / wall, cpu, wall, all, changed)
        }

        // Baseline: nothing captured.
        engine.stopLiveBuffer()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let baseline = await measure("no stream (dormant now)")

        // Before: the stream kept running after Benson went dormant, OCR on every changed frame.
        engine.startLiveBuffer(privacyShieldEnabled: true, excludedAppNames: [])
        engine.setBackgroundFramePreparation(true)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let lingering = await measure("stream + background OCR (dormant before, up to 5 min)")

        // Now: the warm window while the session is awake but idle.
        engine.setBackgroundFramePreparation(false)
        let warm = await measure("stream, no background OCR (awake and idle now, at most 30 s)")

        engine.stopLiveBuffer()
        let report = [baseline, lingering, warm].joined(separator: "\n")
        print("idle CPU:\n" + report)
        if let out = ProcessInfo.processInfo.environment["BENSON_MEASURE_IDLE_CPU_OUT"] {
            try report.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}

private final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var all = 0
    private var changed = 0

    func note(_ change: LiveFrameChange) {
        lock.withLock {
            all += 1
            if !change.isIdle { changed += 1 }
        }
    }

    func reset() {
        lock.withLock {
            all = 0
            changed = 0
        }
    }

    func counts() -> (Int, Int) {
        lock.withLock { (all, changed) }
    }
}
