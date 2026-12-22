import Foundation
import XCTest
@testable import JarvisCore

/// Benson asks before it presses the button that sends a form on a website, unless the user just said to.
final class SubmitCardTests: XCTestCase {

    private func risk(_ label: String, command: String = "", title: String = "Contact us", app: String = "Brave Browser",
                      host: String = "", tainted: Bool = true, op: String = "press") -> SafetyRisk? {
        SafetyGate.evaluateRisk(
            for: ActionStep(op: op, label: label),
            frontmostApp: app,
            targetElementTitle: label,
            webTainted: tainted,
            outbound: SafetyOutboundContext(
                windowTitle: title,
                userAskedToSubmit: OutboundSendPolicy.commandAsksToSubmit(command),
                pageHost: host
            )
        )
    }

    func testTheButtonThatSendsAFormAsksFirst() {
        for label in ["Submit", "SUBMIT", "Submit application", "Submit my order", "Review and submit", "Submit button", "Save & submit"] {
            for op in ["press", "click", "ax_press", "ocr_click"] {
                XCTAssertNotNil(risk(label, command: "apply for this job for me", op: op), "\(label) \(op)")
            }
        }
        XCTAssertNotNil(risk("Submit", tainted: false))
        XCTAssertFalse(risk("Submit")!.canAlwaysAllow)
        XCTAssertFalse(risk("Submit")!.hardBlocked)
    }

    func testNoCardWhenTheUserJustSaidToSubmit() {
        for command in ["fill this in and submit it", "click submit", "Press the submit button, please.", "submit",
                        "put my details in and send it off", "send the form", "send my application",
                        "I want you to submit this", "fill in the form for me and submit it"] {
            XCTAssertTrue(OutboundSendPolicy.commandAsksToSubmit(command), command)
            XCTAssertNil(risk("Submit", command: command), command)
        }
    }

    func testStillAsksWhenTheUserHeldItBackOrMeantSomethingElse() {
        for command in ["fill it in but don't submit it", "don't press the submit button", "stop before you submit it",
                        "fill in the form so I can submit it", "get it ready to submit", "let me check it, then submit",
                        "fill this in, I'll submit it myself", "do everything without actually submitting",
                        "send Anna a message", "fill in the form", "how do I submit this", ""] {
            XCTAssertFalse(OutboundSendPolicy.commandAsksToSubmit(command), command)
            XCTAssertNotNil(risk("Submit", command: command), command)
        }
    }

    func testSearchingSigningInAndOtherButtonsStayQuick() {
        XCTAssertNil(risk("Submit search"))
        XCTAssertNil(risk("Submit query"))
        XCTAssertNil(risk("Submit", title: "Sign in - Example"))
        XCTAssertNil(risk("Submit", title: "Log in to your account"))
        XCTAssertNil(risk("Submit", title: "Search | City Library"))
        XCTAssertNotNil(risk("Submit", title: "Research grant application"), "\"search\" inside another word is not a search page")
        for label in ["Next", "How to submit a claim", "Submissions", "Submitted forms", "Continue", "Cancel"] {
            XCTAssertNil(risk(label), label)
        }
        XCTAssertNil(risk("Submit", app: "Xcode"), "only websites")
    }

    func testDontPressSendIsHeldBackToo() {
        XCTAssertFalse(OutboundSendPolicy.commandAsksToSend("write a reply to John but don't press send"))
        XCTAssertFalse(OutboundSendPolicy.commandAsksToSend("reply to her without actually sending anything, then stop before you send"))
        XCTAssertTrue(OutboundSendPolicy.commandAsksToSend("reply to John and send it"))
    }

    func testTheCardSaysWhatAndWhere() throws {
        let asked = try XCTUnwrap(risk("Submit application", host: "jobs.example.com"))
        let copy = ConfirmCopy(summary: asked.summary, reason: asked.reason, preview: asked.preview)
        XCTAssertEqual(copy.title, "Click “Submit application” on jobs.example.com?")
        XCTAssertEqual(copy.message, "This sends the form. You may not be able to take it back.")
        XCTAssertEqual(copy.detail, "")
    }
}
