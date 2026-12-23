import XCTest
@testable import JarvisCore

/// Who may instruct Benson: the owner, someone who says its name, or a button. Never the room.
final class OwnerVoiceGateTests: XCTestCase {
    private let english = VoiceLexicon.Resolved(.builtIn, preferredLanguages: ["en-US"])

    private func accepts(
        _ words: String, _ speaker: OwnerVoiceGate.Speaker, _ address: OwnerVoiceGate.Address = .openMic,
        moment: OwnerVoiceGate.Moment = .idle, isStop: Bool = false
    ) -> Bool {
        OwnerVoiceGate.decide(words, speaker: speaker, address: address, moment: moment, isStop: isStop, lexicon: english) == .accept
    }

    func testTheRoomIsIgnoredWhateverItSays() {
        let overheard = [
            "Good morning mom", "I need a fridge", "open the door please", "can you send me the address",
            "play that song again", "yes", "go ahead"
        ]
        for words in overheard {
            for moment in [OwnerVoiceGate.Moment.idle, .answering, .working] {
                XCTAssertFalse(accepts(words, .stranger, moment: moment), words)
                XCTAssertFalse(accepts(words, .unknown, moment: moment), words)
            }
        }
    }

    func testTheOwnersTalkWithOthersIsIgnoredToo() {
        for words in ["Good morning mom", "I need a fridge", "I think we should leave around six"] {
            XCTAssertFalse(accepts(words, .owner), words)
        }
    }

    func testTheOwnerFollowsUpWithoutTheName() {
        for words in ["open the second one", "can you close that tab", "scroll down", "what does this page say"] {
            XCTAssertTrue(accepts(words, .owner), words)
        }
        XCTAssertTrue(accepts("yes", .owner, moment: .answering))
        XCTAssertTrue(accepts("use Safari instead", .owner, moment: .working))
    }

    func testTheNameWorksForAnUnknownVoiceButNotForAKnownStranger() {
        XCTAssertTrue(accepts("open mail", .unknown, .name))
        XCTAssertFalse(accepts("open mail", .stranger, .name))
        XCTAssertTrue(accepts("open mail", .stranger, .button))
    }

    func testAnyoneMaySayStop() {
        XCTAssertTrue(accepts("stop", .stranger, moment: .working, isStop: true))
    }

    func testAnUncheckedClipProvesNobody() {
        XCTAssertEqual(OwnerVoiceGate.Speaker.from(nil), .unknown)
        XCTAssertEqual(OwnerVoiceGate.Speaker.from((accepted: true, score: nil)), .unknown)
        XCTAssertEqual(OwnerVoiceGate.Speaker.from((accepted: true, score: 0.8)), .owner)
        XCTAssertEqual(OwnerVoiceGate.Speaker.from((accepted: false, score: 0.1)), .stranger)
    }

    // X14
    func testPlaybackCannotApproveAStep() {
        XCTAssertFalse(OwnerVoiceGate.approves(speaker: .unknown, saidName: false))
        XCTAssertFalse(OwnerVoiceGate.approves(speaker: .stranger, saidName: true))
        XCTAssertTrue(OwnerVoiceGate.approves(speaker: .unknown, saidName: true))
        XCTAssertTrue(OwnerVoiceGate.approves(speaker: .owner, saidName: false))
    }

    func testNobodyElseAddsToACommand() {
        XCTAssertFalse(OwnerVoiceGate.continues("open mail", speaker: .unknown))
        XCTAssertTrue(OwnerVoiceGate.continues("send Sam a message and", speaker: .unknown))
        XCTAssertFalse(OwnerVoiceGate.continues("send Sam a message and", speaker: .stranger))
    }
}
