import Foundation
import XCTest
@testable import JarvisCore

final class Pillar4UpgradeTests: XCTestCase {

    // MARK: - 1. Zero-Leak Privacy Shield Invariant & Cross-Turn State Reconciliation

    func testPrivacyShieldAlwaysRedactsSecretsInBodyTextWithZeroBypass() {
        // Even on a clean browser page where button labels look benign, body text containing a secret
        // must always be redacted — Privacy Shield OCR is never bypassed when privacyShieldEnabled == true.
        let bodyText = "Order confirmation: sk-proj-abcdefghijklmnopqrstuvwxyz1234567890"
        let redacted = PrivacyRedactor.redactText(bodyText)
        XCTAssertFalse(redacted.contains("sk-proj-"), "Secrets in body text must always be redacted: \(redacted)")
        XCTAssertTrue(PrivacyRedactor.mightContainSecretFast(bodyText))
    }

    func testLoopBreakerReconcilesAsyncNextTurnStateDelta() {
        var breaker = LoopBreaker()
        let s1 = StateFingerprint(bundleID: "com.google.Chrome", windowTitle: "Inbox", url: "https://mail.google.com/mail/u/0/#inbox", focusedRoleTitle: "Button:Compose", screenHash: 111)
        let s2 = StateFingerprint(bundleID: "com.google.Chrome", windowTitle: "Compose", url: "https://mail.google.com/mail/u/0/#inbox?compose=new", focusedRoleTitle: "TextField:To", screenHash: 111)

        // Suppose postState momentarily equaled preState right after a click before DOM settled
        _ = breaker.recordTurn(turn: 1, preState: s1, postState: s1, actionSignature: "press:compose", failed: false)
        XCTAssertFalse(breaker.hasRecentStateDelta())

        // When Turn 2 observes the fresh settled URL/window/focus state, reconciliation flips stateChanged -> true!
        breaker.reconcileNextTurnState(s2)
        XCTAssertTrue(breaker.hasRecentStateDelta())
    }

    // MARK: - 2. Voice Timing Alignment (Smart Turn vs Warmup / Pause-Refine) & Ordinals

    func testWarmupAndSpeculativeDraftFireBeforeSmartTurn200ms() {
        let ep = VoiceLexicon.builtIn.endpoint
        XCTAssertLessThan(ep.perceptionWarmupMs, 200, "Perception warmup must fire before 200 ms Smart Turn commit")
        XCTAssertLessThan(ep.earlybird.speculativeDraftMs, 200, "Earlybird speculative draft / pause-refine must overlap before Smart Turn commit")
        XCTAssertLessThan(ep.apple.speculativeDraftMs, 200)
    }

    /// Endpointing is speech behaviour, which stays as it was until the speech measurements decide: a command
    /// that ends on an ordinal or "next" still waits for the rest ("open the first ... tab").
    func testOrdinalEndingsStillWaitForTheRestOfTheCommand() {
        for phrase in ["click the second", "open the first", "go to top", "play the next", "scroll to last"] {
            XCTAssertTrue(
                WakeAndSTTManager.hasTrailingContinuationWord(phrase),
                "'\(phrase)' keeps waiting for a continuation, as before"
            )
        }
        XCTAssertTrue(WakeAndSTTManager.hasTrailingContinuationWord("open safari and"))
        XCTAssertTrue(WakeAndSTTManager.hasTrailingContinuationWord("find the best"))
        XCTAssertFalse(WakeAndSTTManager.hasTrailingContinuationWord("open safari"))
    }

    // MARK: - 3. Earlybird -> Parakeet Refinement (unchanged until the speech measurements decide)

    private func makeEarlybirdUpdate(text: String, confidence: Float) -> EarlybirdUpdate {
        let words = text.split(whereSeparator: \.isWhitespace).map { tok in
            EarlybirdWord(text: String(tok), confidence: confidence)
        }
        return EarlybirdUpdate(time: 1.0, text: text, words: words, guess: [])
    }

    /// No confidence-gated skip at all: every command is heard again by the voice pack, however sure Earlybird is
    /// ("scroll down" once shipped as "down scroll down"; the speech tests).
    func testEveryCommandIsRefinedByParakeet() {
        for (text, conf) in [("open the second tab please", Float(0.97)), ("open the second tab please", 0.99),
                             ("email Sarah Chen", 0.99), ("reply to Sarah that I will call at 5", 0.99)] {
            XCTAssertTrue(
                EarlybirdLocalSTT.shouldRefineWithParakeet(
                    update: makeEarlybirdUpdate(text: text, confidence: conf),
                    commandText: text,
                    wakeWord: "benson",
                    capturedViaWakeWord: false
                ),
                "\(text) at \(conf) is refined"
            )
        }
        XCTAssertTrue(
            EarlybirdLocalSTT.shouldRefineWithParakeet(
                update: makeEarlybirdUpdate(text: "scroll down", confidence: 0.98),
                commandText: "scroll down",
                wakeWord: "benson",
                capturedViaWakeWord: false
            )
        )
        XCTAssertTrue(
            EarlybirdLocalSTT.shouldRefineWithParakeet(
                update: makeEarlybirdUpdate(text: "scroll down", confidence: 0.96),
                commandText: "scroll down",
                wakeWord: "benson",
                capturedViaWakeWord: false
            ),
            "a trivial command below 0.98 is still refined"
        )
        XCTAssertTrue(
            EarlybirdLocalSTT.shouldRefineWithParakeet(
                update: makeEarlybirdUpdate(text: "open github.com", confidence: 0.99),
                commandText: "open github.com",
                wakeWord: "benson",
                capturedViaWakeWord: false
            ),
            "a trivial command is heard again too, even at 0.99"
        )
    }

    /// The choice between the live transcript and the refined one is unchanged: a refined pass that drops most of
    /// a long live transcript is not trusted, a close one is.
    func testRefinedTranscriptChoiceIsUnchanged() {
        let clipped = WakeAndSTTManager.selectBestRefinedTranscript(
            apple: "send a message to alex saying i will be late",
            refined: "be late"
        )
        XCTAssertEqual(clipped.text, "send a message to alex saying i will be late")
        XCTAssertFalse(clipped.usedRefined)
        let close = WakeAndSTTManager.selectBestRefinedTranscript(apple: "open crome", refined: "open chrome")
        XCTAssertEqual(close.text, "open chrome")
        XCTAssertTrue(close.usedRefined)
    }

    // MARK: - 4. OpenRouter Latency Routing & OpenAI Defaults

    func testOpenRouterPreferringLatencyEmitsSortLatency() {
        let base = OpenRouterRouting(zeroRetention: true, fastestFirst: false)
        let lat = base.preferringLatency
        XCTAssertTrue(lat.lowestLatencyFirst)
        let obj = lat.providerObject(endpointURL: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
        XCTAssertEqual(obj?["sort"] as? String, "latency")
        XCTAssertEqual(obj?["zdr"] as? Bool, true)
    }

    func testOpenAIDefaultImageDetailIsAuto() {
        XCTAssertEqual(OpenAIClient.defaultImageDetail, "auto")
    }

    // MARK: - 5. Trimmed InputInjector Glide & Split Perception Telemetry

    func testTrimmedGlideDurationIsSnappy() {
        XCTAssertLessThanOrEqual(InputInjector.scaledGlideDurationMs(distance: 800, maxDurationMs: 10), 12)
        XCTAssertLessThanOrEqual(InputInjector.scaledGlideDurationMs(distance: 20, maxDurationMs: 10), 6)
    }

    func testSplitPerceptionTimingsSurfaceInTraceAndStageRecorder() {
        let perception = LLMPerceptionTiming(
            turn: 1,
            perceptionMs: 85,
            axMs: 24,
            scCaptureMs: 19,
            ocrRedactMs: 12,
            captureMs: 31
        )
        var rec = LLMRequestRecord(
            provider: "OpenAI",
            api: "responses",
            model: "gpt-6-luna",
            streaming: true
        )
        rec.perception = perception
        rec.startUptime = ProcessInfo.processInfo.systemUptime
        rec.sentMs = 20
        rec.totalMs = 420
        let line = LLMLatencyLog.breakdownLine(rec)
        XCTAssertTrue(line.contains("ax 24 ms"), "Breakdown should include split axMs: \(line)")
        XCTAssertTrue(line.contains("sc 19 ms"), "Breakdown should include split scCaptureMs: \(line)")
        XCTAssertTrue(line.contains("ocr 12 ms"), "Breakdown should include split ocrRedactMs: \(line)")

        let recorder = StageTimingRecorder(persistURL: nil)
        recorder.beginTurn(source: "open", wordCount: 4)
        recorder.mark(.dispatch)
        recorder.noteModelRequest(rec)
        let snap = recorder.finishTurn()
        XCTAssertEqual(snap?.axMs, 24)
        XCTAssertEqual(snap?.scCaptureMs, 19)
        XCTAssertEqual(snap?.ocrRedactMs, 12)
    }
}
