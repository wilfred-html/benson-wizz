import XCTest
@testable import JarvisCore

final class ConfirmCardTests: XCTestCase {
    private func card(_ summary: String, _ reason: String = "", _ preview: String = "") -> ConfirmCopy {
        ConfirmCopy(summary: summary, reason: reason, preview: preview)
    }

    func testTitlesArePlainQuestions() {
        XCTAssertEqual(card("Run shell: brew upgrade", "", "brew upgrade").title, "Run this command?")
        XCTAssertEqual(card("Click \"Delete\"", "", "Delete").title, "Click “Delete”?")
        XCTAssertEqual(card("Menu \"Empty Trash\"", "", "Empty Trash").title, "Choose “Empty Trash”?")
        XCTAssertEqual(card("Send in Messages", "", "Hello").title, "Send this in Messages?")
        XCTAssertEqual(card("Run Shortcut \"Morning\"", "", "Morning").title, "Run the “Morning” shortcut?")
        XCTAssertEqual(card("MCP linear: get_issue", "", "linear.get_issue({})").title, "Use get_issue from linear?")
        XCTAssertEqual(card("This has cost $2.00 so far. Keep going?").title, "This has cost $2.00 so far. Keep going?")
    }

    func testCommandsAreShownInFullAndNamesAreNotRepeated() {
        let command = card("Run shell: rm -rf ~/x", "", "rm -rf ~/x")
        XCTAssertEqual(command.detail, "rm -rf ~/x")
        XCTAssertTrue(command.detailIsCode)
        XCTAssertEqual(card("Click \"Delete\"", "", "Delete").detail, "")
        XCTAssertFalse(card("Send in Messages", "", "Hello").detailIsCode)
    }

    func testAnUnknownWarningIsShownAsItIs() {
        XCTAssertEqual(card("Anything", "A brand new warning").message, "A brand new warning")
        XCTAssertEqual(card("Anything").message, "")
    }

    /// Real risks from the gate must not reach the card in the gate's own jargon.
    func testRealRisksReadPlainly() throws {
        func step(_ json: String) throws -> ActionStep { try JSONDecoder().decode(ActionStep.self, from: Data(json.utf8)) }
        let jargon = ["tainted", "injection", "privileged", "exfiltrat", "outbound", "metacharacter", "requires confirmation", "cdp", "mcp"]
        let actions = [
            #"{"op":"shell","command":"brew upgrade"}"#, #"{"op":"shell","command":"rm -rf ~/old"}"#,
            #"{"op":"applescript","script":"do shell script \"whoami\""}"#, #"{"op":"run_shortcut","target":"Morning"}"#,
            #"{"op":"move_file","path":"~/Desktop/a.txt","destination":"~/Desktop/b.txt"}"#,
            #"{"op":"mcp_call","server":"linear","tool":"get_issue"}"#, #"{"op":"key","keys":["cmd","shift","delete"]}"#
        ]
        var checked = 0
        for json in actions {
            for tainted in [false, true] {
                guard let risk = SafetyGate.evaluateRisk(for: try step(json), webTainted: tainted), !risk.hardBlocked else { continue }
                let shown = card(risk.summary, risk.reason, risk.preview)
                let words = (shown.title + " " + shown.message).lowercased()
                for word in jargon { XCTAssertFalse(words.contains(word), "\(json): \(words)") }
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 8)
    }

    // MARK: - Always allow

    func testAlwaysAllowIsOnlyForShortcutsAndLookUps() throws {
        func risk(_ json: String, tainted: Bool = false) throws -> SafetyRisk {
            try XCTUnwrap(SafetyGate.evaluateRisk(for: JSONDecoder().decode(ActionStep.self, from: Data(json.utf8)), webTainted: tainted), json)
        }
        let shortcut = #"{"op":"run_shortcut","target":"Morning"}"#
        XCTAssertTrue(try risk(shortcut).canAlwaysAllow)
        XCTAssertFalse(try risk(shortcut, tainted: true).canAlwaysAllow, "never right after reading a page")
        XCTAssertTrue(try risk(#"{"op":"mcp_call","server":"linear","tool":"get_issue"}"#).canAlwaysAllow)
        for tool in ["delete_issue", "send_email", "getaway_booking", "merge", "issue_list"] {
            XCTAssertFalse(try risk(#"{"op":"mcp_call","server":"linear","tool":"\#(tool)"}"#).canAlwaysAllow, tool)
        }
        for other in [#"{"op":"shell","command":"brew upgrade"}"#, #"{"op":"key","keys":["cmd","shift","delete"]}"#] {
            XCTAssertFalse(try risk(other).canAlwaysAllow, other)
        }
        let delete = try XCTUnwrap(SafetyGate.evaluateRisk(
            for: JSONDecoder().decode(ActionStep.self, from: Data(#"{"op":"click","x":10,"y":10}"#.utf8)),
            targetElementTitle: "Delete", webTainted: false))
        XCTAssertFalse(delete.canAlwaysAllow, "one Delete button must not stand for every Delete button")
    }

    func testLookUpToolNames() {
        for name in ["get_issue", "searchFiles", "list-repos", "_read_page", "Fetch"] { XCTAssertTrue(SafetyGate.isLookUpTool(name), name) }
        for name in ["", "123", "create_issue", "getaway", "readdress_mail", "update_list"] { XCTAssertFalse(SafetyGate.isLookUpTool(name), name) }
    }

    @MainActor
    func testAlwaysAllowedIsKeptUntilRemoved() throws {
        let suite = "benson.tests.alwaysAllowed"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlwaysAllowedStore(defaults: defaults)
        store.add(id: "a", title: "Run the “Morning” shortcut")
        store.add(id: "a", title: "Again")
        XCTAssertEqual(AlwaysAllowedStore(defaults: defaults).items.map(\.title), ["Run the “Morning” shortcut"])
        store.remove(id: "a")
        XCTAssertTrue(AlwaysAllowedStore(defaults: defaults).items.isEmpty)
    }

    // MARK: - Spoken answers

    func testSpokenAnswers() {
        let lexicon = VoiceLexicon.active
        for yes in ["allow", "Allow it", "confirm", "yes, go ahead", "approve", "I want you to allow this"] {
            XCTAssertEqual(WakeAndSTTManager.confirmationAnswer(in: yes, lexicon: lexicon), true, yes)
        }
        for no in ["deny", "cancel", "don't allow", "don’t confirm that", "do not approve", "dont allow it", "I would never allow that", "you can't go ahead", "please don't", "cant allow that", "wont approve", "we shouldnt confirm it"] {
            XCTAssertEqual(WakeAndSTTManager.confirmationAnswer(in: no, lexicon: lexicon), false, no)
        }
        for neither in ["", "what does it do", "allowance", "the weather"] {
            XCTAssertNil(WakeAndSTTManager.confirmationAnswer(in: neither, lexicon: lexicon), neither)
        }
    }

    @MainActor
    func testCardGrowsWithItsText() {
        let short = ConfirmCard.height(copy: card("Click \"Delete\"", "", "Delete"), canSay: true, canAlwaysAllow: false)
        let long = ConfirmCard.height(copy: card("Run shell: x", String(repeating: "Long warning. ", count: 20), String(repeating: "mv a b && ", count: 60)),
                                      canSay: true, canAlwaysAllow: true)
        XCTAssertGreaterThan(short, 120)
        XCTAssertGreaterThan(long, short)
        XCTAssertLessThan(long, 390, "must fit under RestingTypeBarLayout.pillTallestPanelHeight")
    }
}
