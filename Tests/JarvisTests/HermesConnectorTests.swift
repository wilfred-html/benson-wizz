import Foundation
import XCTest
@testable import JarvisCore

/// The "ask Wiz" connector: what counts as a request to Wiz, where the key may go, and the Hermes 0.23.6 wire format.
final class HermesConnectorTests: XCTestCase {

    // MARK: - Spoken commands

    func testRequestsToWiz() {
        XCTAssertEqual(HermesVoiceCommand.parse("ask Wiz to check the server backups"), .ask("check the server backups"))
        XCTAssertEqual(HermesVoiceCommand.parse("Ask whiz, what did I miss today?"), .ask("what did I miss today?"))
        XCTAssertEqual(HermesVoiceCommand.parse("tell my Hermes please to tidy the notes"), .ask("tidy the notes"))
        XCTAssertEqual(HermesVoiceCommand.parse("have Wiz draft a reply to Rain"), .ask("draft a reply to Rain"))
    }

    func testBackgroundRequestsLoseOnlyTheDeliveryWording() {
        XCTAssertEqual(HermesVoiceCommand.parse("ask Wiz to research flights in the background"), .background("research flights"))
        XCTAssertEqual(HermesVoiceCommand.parse("ask Wiz in the background to research flights"), .background("research flights"))
        XCTAssertEqual(HermesVoiceCommand.parse("ask Wiz to research flights and send it to Telegram"), .background("research flights"))
        XCTAssertEqual(
            HermesVoiceCommand.parse("ask Wiz to check my mail and message Bob on Telegram"),
            .ask("check my mail and message Bob on Telegram"),
            "messaging someone else is part of the work, not where the answer goes"
        )
    }

    func testStatusAndStop() {
        XCTAssertEqual(HermesVoiceCommand.parse("What's Wiz doing?"), .status)
        XCTAssertEqual(HermesVoiceCommand.parse("what is wiz working on right now"), .status)
        XCTAssertEqual(HermesVoiceCommand.parse("Wiz status"), .status)
        XCTAssertEqual(HermesVoiceCommand.parse("stop Wiz"), .stop)
        XCTAssertEqual(HermesVoiceCommand.parse("tell Wiz to stop"), .stop)
        XCTAssertEqual(HermesVoiceCommand.parse("ask Wiz to stop the staging server"), .ask("stop the staging server"))
        XCTAssertEqual(HermesVoiceCommand.parse("ask Wiz"), .incomplete)
        XCTAssertEqual(HermesVoiceCommand.parse("ask Wiz to"), .incomplete)
    }

    func testOtherCommandsStayWithBenson() {
        for command in [
            "open YouTube", "ask the assistant to wait", "play Wiz Khalifa", "search for Hermes bags",
            "type ask Wiz to call me", "ask Wizards of the Coast for a refund", "stop", "what is this?",
            "click the button that says ask Wiz"
        ] {
            XCTAssertNil(HermesVoiceCommand.parse(command), command)
            XCTAssertFalse(HermesVoiceCommand.isAddressed(command), command)
        }
    }

    /// While the sentence is still being spoken it must already be kept from Benson's own model.
    func testUnfinishedRequestsAreRecognizedAsAddressed() {
        XCTAssertTrue(HermesVoiceCommand.isAddressed("ask Wiz"))
        XCTAssertTrue(HermesVoiceCommand.isAddressed("ask Wiz to che"))
    }

    // MARK: - Address

    func testAddressIsNormalized() throws {
        for raw in [
            "https://vps.example.ts.net", " https://vps.example.ts.net/ ", "vps.example.ts.net",
            "https://vps.example.ts.net/v1/", "https://vps.example.ts.net/health"
        ] {
            XCTAssertEqual(try HermesEndpoint(raw).url("v1/runs").absoluteString, "https://vps.example.ts.net/v1/runs", raw)
        }
        XCTAssertEqual(try HermesEndpoint("localhost:8642").url("health").absoluteString, "http://localhost:8642/health")
    }

    func testAddressRefusesAnythingThatCouldExposeTheKey() {
        func error(_ raw: String) -> HermesError? {
            do { _ = try HermesEndpoint(raw); return nil } catch { return error as? HermesError }
        }
        XCTAssertEqual(error("http://vps.example.ts.net"), .insecureAddress)
        XCTAssertEqual(error("http://100.64.0.1:8642"), .insecureAddress)
        XCTAssertEqual(error("http://localhost.example.com"), .insecureAddress)
        XCTAssertEqual(error("https://user:pass@vps.example.ts.net"), .invalidAddress)
        XCTAssertEqual(error("ftp://vps.example.ts.net"), .invalidAddress)
        XCTAssertEqual(error("  "), .notConfigured)
        XCTAssertThrowsError(try HermesClient(address: "https://vps.example.ts.net", apiKey: nil)) {
            XCTAssertEqual($0 as? HermesError, .notConfigured)
        }
    }

    // MARK: - Wire format

    func testEventLines() throws {
        let started = try XCTUnwrap(HermesRunEvent(
            line: #"data: {"event": "tool.started", "run_id": "run_1", "timestamp": 1.5, "tool": "web_search", "preview": "flights\nto Durban", "seq": 4}"#
        ))
        XCTAssertEqual(started.sequence, 4)
        XCTAssertFalse(started.isTerminal)
        XCTAssertEqual(HermesRunManager.step(for: started), "using web search: flights")

        let done = HermesRunEvent(line: #"data: {"event": "run.completed", "run_id": "run_1", "output": "ok", "seq": 9}"#)
        XCTAssertEqual(done?.isTerminal, true)

        for line in [": keepalive", ": stream closed", "id: 4", "", "data: not json"] {
            XCTAssertNil(HermesRunEvent(line: line), line)
        }
    }

    private func status(_ json: String) throws -> HermesRunStatus {
        try HermesRunStatus(json: XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]))
    }

    func testStatus() throws {
        let done = try status(#"{"status": "completed", "output": "Backups are fine."}"#)
        XCTAssertTrue(done.isTerminal)
        XCTAssertEqual(done.output, "Backups are fine.")
        XCTAssertFalse(try status(#"{"status": "unknown"}"#).isTerminal)
        XCTAssertFalse(try status(#"{"status": "a_later_state"}"#).isTerminal)
        XCTAssertThrowsError(try status(#"{"ok": true}"#))
    }

    /// A gateway that owns sessions takes exactly these three fields and refuses the answer otherwise.
    func testApprovalAnswerNamesTheExactRequest() throws {
        let waiting = try status("""
        {"status": "waiting_for_approval", "execution_generation": 3, "pending_controls": [
            {"kind": "approval", "prompt_id": "p1", "execution_generation": 3, "command": "rm -r /tmp/old",
             "description": "recursive delete", "choices": ["once", "deny"]}]}
        """)
        let approval = try XCTUnwrap(waiting.approval)
        XCTAssertEqual(approval.command, "rm -r /tmp/old")
        let answer = approval.answer(approved: true)
        XCTAssertEqual(Set(answer.keys), ["request_id", "execution_generation", "choice"])
        XCTAssertEqual(answer["request_id"] as? String, "p1")
        XCTAssertEqual(answer["execution_generation"] as? Int, 3)
        XCTAssertEqual(answer["choice"] as? String, "once")
        XCTAssertEqual(approval.answer(approved: false)["choice"] as? String, "deny")
    }

    func testApprovalFromAGatewayWithoutSessionOwnership() throws {
        let waiting = try status(#"{"status": "waiting_for_approval", "approval": {"command": "reboot", "request_id": "r1"}}"#)
        XCTAssertEqual(try Set(XCTUnwrap(waiting.approval).answer(approved: true).keys), ["request_id", "choice"])
        XCTAssertNil(try status(#"{"status": "running", "pending_controls": []}"#).approval)
    }

    func testApprovalCardIsAboutTheServerAndShowsTheWholeCommand() {
        let command = "rm -rf /srv/" + String(repeating: "x", count: 1_000) + " end"
        // Benson's own wording for "destructive" says "on your computer", which would be wrong here.
        let copy = ConfirmCopy(summary: ConfirmCopy.serverCommand, reason: "destructive delete", preview: command)
        XCTAssertEqual(copy.title, "Let Wiz run this on your server?")
        XCTAssertEqual(copy.message, "destructive delete")
        XCTAssertEqual(copy.detail, command)
        XCTAssertTrue(copy.detailIsCode)
    }

    /// Hermes reads a bare "1m" as every minute. The job must run once.
    func testBackgroundJobRunsOnceAndAnswersOnTelegram() {
        let job = HermesClient.backgroundJob("research flights")
        XCTAssertEqual(job["schedule"] as? String, "in 1m")
        XCTAssertEqual(job["repeat"] as? Int, 1)
        XCTAssertEqual(job["deliver"] as? String, "telegram")
        XCTAssertEqual(job["prompt"] as? String, "research flights")
    }

    func testServerErrors() {
        func failure(_ status: Int, _ body: String) -> HermesError {
            HermesClient.failure(status: status, body: Data(body.utf8), key: "secret-key-value-123")
        }
        XCTAssertEqual(failure(401, #"{"error": {"message": "Invalid gateway API key"}}"#), .unauthorized)
        XCTAssertEqual(failure(404, #"{"error": {"message": "Run not found", "code": "run_not_found"}}"#), .runNotFound)
        XCTAssertEqual(failure(429, "{}"), .busy)
        XCTAssertEqual(failure(502, ""), .unreachable, "a restarting gateway behind Tailscale")
        XCTAssertTrue(failure(503, #"{"error": {"message": "runtime_draining"}}"#).isTransient)
        XCTAssertFalse(failure(400, "{}").isTransient)
        XCTAssertEqual(failure(400, #"{"error": "Schedule is required"}"#), .server(status: 400, message: "Schedule is required"))
        XCTAssertFalse("\(failure(500, #"{"error": "bad secret-key-value-123"}"#))".contains("secret-key-value-123"))
        XCTAssertTrue(HermesClient.mapped(URLError(.cancelled)) is CancellationError)
        XCTAssertEqual(HermesClient.mapped(URLError(.cannotFindHost)) as? HermesError, .unreachable)
    }

    func testAPartialAnswerIsNotPresentedAsFinished() {
        XCTAssertEqual(HermesRunManager.answerText("Half of it", stoppedShort: false), "Half of it")
        XCTAssertTrue(HermesRunManager.answerText("Half of it", stoppedShort: true).contains("stopped before finishing"))
    }

    func testSettingsAreSearchable() {
        XCTAssertEqual(SettingsSearch.results(for: "wiz"), [SettingsIndex.hermesAddress, SettingsIndex.hermesKey, SettingsIndex.hermesContext])
        XCTAssertTrue(SettingsSearch.results(for: "tailscale").contains(SettingsIndex.hermesAddress))
    }

    /// An official release has no Wiz, so a merge that brings the original project's update key back must fail here.
    func testThisVersionNeverReplacesItselfWithAnOfficialRelease() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = try String(contentsOf: root.appendingPathComponent("Resources/update-public-key.txt"), encoding: .utf8)
        let key = file.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.joined()
        XCTAssertEqual(key.trimmingCharacters(in: .whitespaces), "")
    }

    // MARK: - Shared context

    private func message(_ role: ConversationMessage.Role, _ text: String) -> ConversationMessage {
        ConversationMessage(role: role, text: text)
    }

    func testAFinishedTaskIsReportedWithItsSteps() throws {
        let messages = [
            message(.user, "USER COMMAND: older"), message(.assistant, "Replied: old [TASK COMPLETED]"),
            message(.user, "USER COMMAND: open the budget\nOS: macOS"), message(.assistant, "Ran: open_app Numbers [OK]"),
            message(.user, "OS: macOS"), message(.assistant, "Replied: Opened it. [TASK COMPLETED]"),
        ]
        let activity = try XCTUnwrap(HermesActivity.task("open the budget", in: messages, from: 2))
        XCTAssertEqual(activity.request, "open the budget")
        XCTAssertEqual(activity.reply, "Ran: open_app Numbers [OK]\nReplied: Opened it.")
        XCTAssertTrue(activity.isFinished)

        let cutOff = try XCTUnwrap(HermesActivity.task("open the budget", in: Array(messages.prefix(4)), from: 2))
        XCTAssertFalse(cutOff.isFinished)
        XCTAssertNil(HermesActivity.task("side talk", in: messages, from: messages.count), "ignored speech leaves no trace")
        XCTAssertNil(HermesActivity.task("open the budget", in: Array(messages.prefix(3)), from: 2), "nothing done yet")
    }

    func testOnlyTheOwnStepsOfATaskAreReported() throws {
        let messages = [
            message(.user, "USER COMMAND: first"), message(.assistant, "Ran: click [OK]"),
            message(.user, "USER COMMAND: second"), message(.assistant, "Replied: done [TASK COMPLETED]"),
        ]
        let first = try XCTUnwrap(HermesActivity.task("first", in: messages, from: 0))
        XCTAssertEqual(first.reply, "Ran: click [OK]")
        XCTAssertFalse(first.isFinished)
    }

    func testNotesFromTheServerReachThePromptWithTheirMarker() throws {
        let json: [String: Any] = ["id": 7, "at": 1_760_000_000.5, "place": "Telegram", "request": "find a hotel", "answer": "The Palms, 90 euros."]
        let note = try XCTUnwrap(HermesNote(json: json))
        let text = try XCTUnwrap(HermesSharedContext.background([note]))
        XCTAssertTrue(text.contains(note.marker))
        XCTAssertTrue(text.contains("Telegram\nUser: find a hotel\nWiz: The Palms, 90 euros."))
        XCTAssertNil(HermesSharedContext.background([]))
        XCTAssertNil(HermesNote(json: ["id": 7]))
    }
}
