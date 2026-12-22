import XCTest
@testable import JarvisCore

/// "Wait" and "no" while a task runs: speech holds new actions; a correction re-plans; anything else carries on.
final class VoiceHoldTests: XCTestCase {

    func testCorrectionsAndAnswersAreRecognized() {
        for text in ["no", "nope", "wait", "no the other one", "not that one", "the other one", "actually open the second one",
                     "hold on", "wait a second", "yes", "yeah", "ok", "the blue one", "um no", "benson stop scrolling",
                     "go back", "never mind", "wrong one", "the first one", "instead use safari"] {
            XCTAssertTrue(VoiceHoldPolicy.startsLikeCorrection(text), text)
        }
        for text in ["did you see the game", "I think we should leave", "she said the meeting moved", "good morning",
                     "yeah so anyway I told him", "okay we need to talk about the budget", "how are you doing today",
                     "I told Benson about it yesterday"] {
            XCTAssertFalse(VoiceHoldPolicy.startsLikeCorrection(text), text)
        }
    }

    func testShortCorrectionsPassTheShortWordGate() {
        XCTAssertTrue(VoiceHoldPolicy.isShortCorrection("no"))
        XCTAssertTrue(VoiceHoldPolicy.isShortCorrection("yes"))
        XCTAssertTrue(VoiceHoldPolicy.isShortCorrection("not that one"))
        XCTAssertFalse(VoiceHoldPolicy.isShortCorrection("top"), "a lone word that is no cue stays dropped")
        XCTAssertFalse(VoiceHoldPolicy.isShortCorrection("uh"))
        XCTAssertFalse(VoiceHoldPolicy.isShortCorrection("no I want you to open the report in numbers please"))
    }

    func testNoiseWithoutWordsCarriesOn() {
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "", heldMs: 300, ended: false), .hold)
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "", heldMs: VoiceHoldPolicy.noWordsReleaseMs, ended: false), .release("no words"))
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "um", heldMs: 1000, ended: false), .release("no words"))
    }

    func testOtherSpeechCarriesOnAfterAFewWords() {
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "did you", heldMs: 600, ended: false), .hold)
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "did you see", heldMs: 900, ended: false), .release("not a correction"))
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "thanks", heldMs: 1500, ended: true), .release("not a correction"))
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "hmm", heldMs: 400, ended: false), .hold)
    }

    func testACorrectionHoldsUntilItEndsThenRedirects() {
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "no the other", heldMs: 900, ended: false), .hold)
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "no the other one", heldMs: 1800, ended: true), .redirect)
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "wait", heldMs: 1400, ended: true), .redirect)
        // A correction that never ends still re-plans, at the cap.
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "actually", heldMs: VoiceHoldPolicy.maxCorrectionHoldMs, ended: false), .redirect)
    }

    func testAnAnswerWordOnlyCountsWhenTheUtteranceIsShort() {
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "yeah", heldMs: 500, ended: false), .hold)
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "yeah", heldMs: 1300, ended: true), .redirect)
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "yeah so anyway", heldMs: 1100, ended: false), .release("not a correction"))
    }

    func testTalkAboutBensonIsNotACorrection() {
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "I told Benson about it yesterday", heldMs: 1500, ended: false), .release("not a correction"))
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "benson the other one", heldMs: 1500, ended: true), .redirect)
    }

    func testWithoutOpenMicOnlyTheWakeWordSteers() {
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "no the other one", heldMs: 1500, ended: false, wakeWordRequired: true), .release("not a correction"))
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "benson no the other one", heldMs: 1500, ended: true, wakeWordRequired: true), .redirect)
    }

    func testThirdPersonSpeechCarriesOn() {
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "if I say benson open youtube", heldMs: 900, ended: false), .release("not meant for Benson"))
    }

    func testTheTopBarSaysListeningWhileHolding() {
        func title(_ phase: JarvisPhase, holding: Bool) -> String {
            StatusPillController.resolvedStatusTitle(
                phase: phase, liveStatusText: "Clicking", isScreenRecording: false, recordingCountdown: nil,
                isGuideActive: false, guideProgressLabel: "", isHoldingForVoice: holding
            )
        }
        XCTAssertEqual(title(.acting, holding: true), "Listening")
        XCTAssertEqual(title(.thinking, holding: true), "Listening")
        XCTAssertEqual(title(.acting, holding: false), "Clicking")
        XCTAssertEqual(title(.confirming, holding: true), "Waiting for you", "a confirmation card keeps its own label")
    }

    // MARK: When a hold starts

    func testSoundWithoutWordsNeverStartsAHold() {
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "", onsetMsAfterCommit: nil), "a voice-activity onset alone")
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "um", onsetMsAfterCommit: nil))
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "uh hmm", onsetMsAfterCommit: 3000), "fillers are no words")
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "a", onsetMsAfterCommit: 3000), "single letters come out of noise")
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "no", onsetMsAfterCommit: nil))
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "did", onsetMsAfterCommit: 3000), "a real word may still turn into a correction")
    }

    func testTheCommandsOwnTailStartsNothing() {
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "beats", onsetMsAfterCommit: 150), "the command's last word again")
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "please", onsetMsAfterCommit: 300))
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "and play lofi", onsetMsAfterCommit: 400))
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "thanks", onsetMsAfterCommit: -50), "speech from before the commit")
        // A correction right after the command still holds at its first word.
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "no", onsetMsAfterCommit: 200))
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "wait", onsetMsAfterCommit: 100))
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "the other one", onsetMsAfterCommit: 300))
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "benson the other one", onsetMsAfterCommit: 300))
        // Later speech is no tail.
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "beats", onsetMsAfterCommit: VoiceHoldPolicy.commandTailMs))
    }

    func testChatterAlreadyUnderWayStartsNothing() {
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "did you see the game", onsetMsAfterCommit: nil), "it would carry on at once")
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "no I meant the other one", onsetMsAfterCommit: nil))
    }

    func testWithoutOpenMicOnlyTheWakeWordStartsAHold() {
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "no the other one", onsetMsAfterCommit: nil, wakeWordRequired: true))
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "benson", onsetMsAfterCommit: nil, wakeWordRequired: true))
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "benson no", onsetMsAfterCommit: nil, wakeWordRequired: true))
    }

    // MARK: Replay

    func testReplayTimesTheHold() {
        let noise = VoiceRegressionHarness.replayVoiceHold("")
        XCTAssertFalse(noise.redirected)
        XCTAssertEqual(noise.heldMs, 0, "noise starts no hold")
        XCTAssertEqual(VoiceRegressionHarness.replayVoiceHold("", holdStartsOnWords: false).heldMs, VoiceHoldPolicy.noWordsReleaseMs,
                       "the old rule held about a second on noise")
        let chat = VoiceRegressionHarness.replayVoiceHold("did you see the game last night")
        XCTAssertFalse(chat.redirected)
        XCTAssertLessThanOrEqual(chat.heldMs, 800, "three words in, Benson carries on")
        let fix = VoiceRegressionHarness.replayVoiceHold("no the other one")
        XCTAssertTrue(fix.redirected)
        let quickFix = VoiceRegressionHarness.replayVoiceHold("no", onsetMsAfterCommit: 200)
        XCTAssertTrue(quickFix.redirected, "a correction right after the command still re-plans")
        let tail = VoiceRegressionHarness.replayVoiceHold("please", onsetMsAfterCommit: 250)
        XCTAssertEqual(tail.heldMs, 0, "the command's own tail holds nothing")
        XCTAssertGreaterThan(VoiceRegressionHarness.replayVoiceHold("please", onsetMsAfterCommit: 250, holdStartsOnWords: false).heldMs, 900)
    }

    /// False holds on the shared voice corpus: nothing said to someone else (or about Benson) reads as a
    /// correction, and it holds actions for about a second at most. Noise and the tail of the command just given
    /// hold nothing at all.
    func testCorpusFalseHolds() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Shared/\(VoiceRegressionHarness.corpusFileName)")
        let corpus = try VoiceRegressionHarness.decodeCorpus(try Data(contentsOf: url))
        let before = VoiceRegressionHarness.holdReport(corpus, holdStartsOnWords: false)
        let report = VoiceRegressionHarness.holdReport(corpus)
        print("VOICEHOLD before (onset starts the hold): \(before.summary)")
        print("VOICEHOLD after (first word starts the hold): \(report.summary)")
        XCTAssertEqual(report.falseRedirects, [], "speech not meant for Benson read as a correction")
        XCTAssertLessThanOrEqual(report.notForBensonMaxMs, 1500)
        // New instructions said mid-task are for Benson: holding while they are spoken is right. The longest
        // is one with a long thinking pause before its third word.
        XCTAssertLessThanOrEqual(report.commandsMaxMs, 2500)
        XCTAssertEqual(report.commandRedirects, 0)
        XCTAssertEqual(report.noiseHolds, 0, "noise and the command's own tail must not hold actions")
        XCTAssertEqual(before.noiseHolds, before.noiseCount, "the old rule held on every one of them")
        XCTAssertLessThanOrEqual(report.notForBensonP50Ms, before.notForBensonP50Ms)
        XCTAssertLessThanOrEqual(report.commandsP50Ms, before.commandsP50Ms)
        // The corrections in the corpus's open-mic list still read as corrections.
        for text in corpus.openMicCommands where ["no the other one", "the blue one"].contains(text) {
            XCTAssertTrue(VoiceRegressionHarness.replayVoiceHold(text).redirected, text)
        }
    }
}
