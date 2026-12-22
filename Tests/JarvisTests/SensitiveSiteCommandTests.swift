import XCTest
@testable import JarvisCore

/// With a bank or password manager tab in front, Benson refuses only what would look at, read or act on that tab:
/// a question answered from knowledge and opening or switching to another app, site or tab still run.
final class SensitiveSiteCommandTests: XCTestCase {
    func testKnowledgeQuestionsAreAnswered() {
        for question in [
            "what is the capital of France",
            "how many ounces are in a cup",
            "benson, who wrote Pride and Prejudice?",
            "explain how a mortgage works",
            "what time is it in Tokyo"
        ] {
            XCTAssertEqual(SensitiveSiteCommandPolicy.verdict(for: question, wakeWord: "benson"), .answer, question)
            XCTAssertTrue(SensitiveSiteCommandPolicy.allowsWhileHidden(question, wakeWord: "benson"), question)
        }
    }

    func testOpeningOrSwitchingToAnotherAppSiteOrTabRuns() {
        for command in [
            "open Notes",
            "benson open slack",
            "please open Spotify and play my liked songs",
            "take me to youtube.com",
            "go to youtube and search for lofi",
            "switch to Slack and tell Bob I'm running late",
            "launch Mail",
            "pull up github",
            "visit example.org",
            "open system settings",
            "open a new tab",
            "new tab",
            "next tab",
            "switch to tab 2",
            "go to the YouTube tab",
            "can you open messages"
        ] {
            XCTAssertEqual(SensitiveSiteCommandPolicy.verdict(for: command, wakeWord: "benson"), .leave, command)
        }
    }

    func testAnythingThatUsesTheTabIsRefused() {
        for command in [
            "what's my balance",
            "summarize this page",
            "read me my last transaction",
            "click Transfer",
            "type my username",
            "scroll down",
            "close this tab",
            "go back",
            "reload the page",
            "fill in the form",
            "open this link",
            "open the menu",
            "take me to my account settings",
            "open my account",
            "what's on my screen",
            "copy the account number",
            "log in"
        ] {
            XCTAssertEqual(SensitiveSiteCommandPolicy.verdict(for: command, wakeWord: "benson"), .refuse, command)
            XCTAssertFalse(SensitiveSiteCommandPolicy.allowsWhileHidden(command, wakeWord: "benson"), command)
        }
    }

    func testANavigationLeadAloneOrAnEmptyCommandIsRefused() {
        XCTAssertEqual(SensitiveSiteCommandPolicy.verdict(for: "open", wakeWord: "benson"), .refuse)
        XCTAssertEqual(SensitiveSiteCommandPolicy.verdict(for: "", wakeWord: "benson"), .refuse)
        XCTAssertEqual(SensitiveSiteCommandPolicy.verdict(for: "switch to it", wakeWord: "benson"), .refuse)
        XCTAssertEqual(SensitiveSiteCommandPolicy.verdict(for: "go to this tab", wakeWord: "benson"), .refuse)
    }

    /// A browser hidden only for the site in its tab is not a hidden app: tab and window shortcuts that move away
    /// still reach it. A browser the user hides by name stays hidden whatever its tab shows.
    @MainActor
    func testABrowserHiddenForItsSiteIsNotAHiddenApp() {
        let guardian = SensitiveSiteGuard.shared
        guardian.setHiddenForTesting([
            .init(pid: 515_151, appName: "Google Chrome", bundleID: "com.google.Chrome", match: .builtIn)
        ])
        defer { guardian.setHiddenForTesting([]) }
        XCTAssertTrue(PrivacyAppPolicy.isPrivacyBlocked(appName: "Google Chrome", bundleID: "com.google.Chrome", userExcludedApps: []))
        XCTAssertFalse(PrivacyAppPolicy.isPrivacyBlockedAsApp(appName: "Google Chrome", bundleID: "com.google.Chrome", userExcludedApps: []))
        XCTAssertTrue(PrivacyAppPolicy.isPrivacyBlockedAsApp(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            userExcludedApps: ["Google Chrome"]
        ))
        XCTAssertTrue(PrivacyAppPolicy.isPrivacyBlockedAsApp(appName: "1Password", bundleID: "com.1password.1password", userExcludedApps: []))

        // Opening another app or site is not a UI step in the hidden browser, so SafetyGate lets it through;
        // pressing keys or clicking in that browser stays blocked with the site line.
        let open = ActionStep(op: "open_app", target: "Notes")
        XCTAssertNil(SafetyGate.evaluateRisk(for: open, frontmostApp: "Google Chrome", frontmostBundleID: "com.google.Chrome"))
        let key = ActionStep(op: "key", key: "return")
        let risk = SafetyGate.evaluateRisk(for: key, frontmostApp: "Google Chrome", frontmostBundleID: "com.google.Chrome")
        XCTAssertEqual(risk?.hardBlocked, true)
        XCTAssertEqual(risk?.reason, SensitiveSites.refusal(for: .builtIn))
    }

    func testTheRefusalStaysPlain() {
        for match in [SensitiveSites.Match.builtIn, .hiddenByUser] {
            let line = SensitiveSites.refusal(for: match)
            XCTAssertFalse(line.contains("\u{2014}"))
            XCTAssertFalse(line.contains("\u{2013}"))
        }
    }
}
