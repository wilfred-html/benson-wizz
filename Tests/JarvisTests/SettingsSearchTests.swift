import Foundation
import XCTest
@testable import JarvisCore

final class SettingsSearchTests: XCTestCase {

    // MARK: - Index

    func testEveryEntryHasAUniqueID() {
        let ids = SettingsIndex.all.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "duplicate settings search ids")
    }

    func testEveryPageHasSearchableSettings() {
        let pages = Set(SettingsIndex.all.map(\.page))
        for page in SettingsPage.allCases {
            XCTAssertTrue(pages.contains(page), "\(page) has no searchable settings")
        }
    }

    func testEntryLookupByID() {
        XCTAssertEqual(SettingsIndex.entry(withID: SettingsIndex.launchAtLogin.id), SettingsIndex.launchAtLogin)
        XCTAssertNil(SettingsIndex.entry(withID: "no.such.setting"))
    }

    func testTitlesAvoidEmDashes() {
        for entry in SettingsIndex.all {
            XCTAssertFalse(entry.title.contains("\u{2014}"), entry.title)
        }
        for page in SettingsPage.allCases {
            XCTAssertFalse(page.summary.contains("\u{2014}"), page.title)
        }
    }

    // MARK: - Matching

    func testBlankQueryMatchesNothingAndListsEveryPage() {
        XCTAssertTrue(SettingsSearch.results(for: "").isEmpty)
        XCTAssertTrue(SettingsSearch.results(for: "   ").isEmpty)
        XCTAssertEqual(SettingsSearch.pages(matching: " "), SettingsPage.allCases)
    }

    func testFindsSettingByName() {
        let results = SettingsSearch.results(for: "launch")
        XCTAssertEqual(results.first, SettingsIndex.launchAtLogin)
    }

    func testMatchingIgnoresCaseAccentsAndExtraSpaces() {
        XCTAssertEqual(SettingsSearch.results(for: "  LAUNCH   at  ").first, SettingsIndex.launchAtLogin)
        XCTAssertTrue(SettingsSearch.results(for: "mícrophone").contains(SettingsIndex.microphone))
    }

    func testEveryWordMustMatch() {
        let results = SettingsSearch.results(for: "push mode")
        XCTAssertEqual(results, [SettingsIndex.pushToTalkMode])
        XCTAssertTrue(SettingsSearch.results(for: "wake zebra").isEmpty)
    }

    func testFindsSettingByOtherWords() {
        XCTAssertTrue(SettingsSearch.results(for: "ollama").contains(SettingsIndex.customEndpoint))
        XCTAssertTrue(SettingsSearch.results(for: "1password").contains(SettingsIndex.hiddenApps))
        XCTAssertTrue(SettingsSearch.results(for: "bank").contains(SettingsIndex.hiddenApps))
        // Former settings lead to where their automatic behaviour now lives.
        XCTAssertTrue(SettingsSearch.results(for: "privacy shield").contains(SettingsIndex.hiddenApps))
        XCTAssertTrue(SettingsSearch.results(for: "speech engine").contains(SettingsIndex.voicePack))
        XCTAssertTrue(SettingsSearch.results(for: "deep model").contains(SettingsIndex.effort))
    }

    /// The settings that became automatic or were removed have no row and no search entry any more.
    func testRemovedSettingsAreGoneFromTheIndex() {
        let removedIDs = [
            "general.topBarPosition", "voice.interrupt", "voice.speechEngine", "voice.parakeetModel", "voice.groqKey",
            "voice.ignoreSideConversation", "voice.wakeWordDuringMedia", "voice.pauseWhenLocked",
            "voice.smartSpeechDetection", "model.exactEffort", "model.autoBoost", "model.deepEscalation",
            "model.speculativeOverlap", "model.openAIFastMode", "model.openAIWebSocket", "model.trimAccessibilityList",
            "model.cropToActiveWindow", "model.screenshotHistory", "model.screenshotEveryTurn",
            "model.skipNavigationScreenshot", "model.dropEarlierScreenshots", "model.highResScreenshots",
            "model.checkFinishedTasks", "model.doubleCheck", "model.snapNearMiss", "permissions.tryDemo",
            "permissions.testCommand", "privacy.shield", "privacy.countdownSending", "privacy.countdownLinks",
            "privacy.instantShortcuts", "models.silero", "models.earlybird", "activity.resetSpending",
            "activity.memory", "local.clickModelAllClicks"
        ]
        for id in removedIDs {
            XCTAssertNil(SettingsIndex.entry(withID: id), id)
        }
        XCTAssertTrue(SettingsSearch.results(for: "groq").isEmpty)
        XCTAssertTrue(SettingsSearch.results(for: "barge").isEmpty)
    }

    func testProviderSpecificRowsShowOnlyForTheirProvider() {
        func visible(_ provider: LLMProviderChoice, model: String = OpenRouterCatalog.defaultModel) -> [SettingsSearchEntry] {
            SettingsIndex.visibleEntries(provider: provider, openRouterModelID: model)
        }
        XCTAssertTrue(visible(.openAI).contains(SettingsIndex.openAITerra))
        XCTAssertFalse(visible(.anthropic).contains(SettingsIndex.openAITerra))
        XCTAssertTrue(visible(.anthropic).contains(SettingsIndex.serverWebSearch))
        XCTAssertFalse(visible(.openAI).contains(SettingsIndex.serverWebSearch))
        XCTAssertTrue(visible(.custom).contains(SettingsIndex.numberedMarks))
        XCTAssertTrue(visible(.custom).contains(SettingsIndex.clickCoordinates))
        XCTAssertFalse(visible(.anthropic).contains(SettingsIndex.numberedMarks))
        XCTAssertFalse(visible(.openRouter).contains(SettingsIndex.numberedMarks), "Claude on OpenRouter reads coordinates well")
        XCTAssertTrue(visible(.openRouter, model: "deepseek/deepseek-v4-flash").contains(SettingsIndex.numberedMarks))
        XCTAssertTrue(visible(.openRouter).contains(SettingsIndex.openRouterModel))
        XCTAssertFalse(visible(.anthropic).contains(SettingsIndex.openRouterModel))
        // A search for a row another provider would show finds nothing to point at.
        XCTAssertTrue(SettingsSearch.results(for: "terra", in: visible(.anthropic)).isEmpty)
        XCTAssertEqual(SettingsSearch.results(for: "terra", in: visible(.openAI)), [SettingsIndex.openAITerra])
        // The provider row still answers for local models.
        XCTAssertTrue(SettingsSearch.results(for: "ollama", in: visible(.anthropic)).contains(SettingsIndex.provider))
    }

    func testTitleMatchesRankAboveKeywordMatches() {
        // "Microphone" (title) should come before "Microphone access" only by order, and both
        // before settings that merely list "mic" among their other words.
        let results = SettingsSearch.results(for: "microphone")
        XCTAssertEqual(Array(results.prefix(2)), [SettingsIndex.microphone, SettingsIndex.micPermission])
        let keyword = SettingsSearch.results(for: "silero")
        XCTAssertEqual(keyword.first, SettingsIndex.voicePack)
    }

    func testResultsKeepPageOrderForTies() {
        let results = SettingsSearch.results(for: "delete")
        let order = results.map { SettingsIndex.all.firstIndex(of: $0)! }
        XCTAssertEqual(order, order.sorted())
        XCTAssertFalse(results.isEmpty)
    }

    func testPagesMatchByNameOrByASetting() {
        XCTAssertEqual(SettingsSearch.pages(matching: "privacy").first, .privacy)
        XCTAssertTrue(SettingsSearch.pages(matching: "ollama").contains(.modelAndKeys))
        XCTAssertEqual(SettingsSearch.pages(matching: "ollama"), [.modelAndKeys])
        XCTAssertTrue(SettingsSearch.pages(matching: "qwxz").isEmpty)
    }

    func testAdvancedSettingsAreMarked() {
        for entry in [SettingsIndex.stopShortcut, SettingsIndex.echoCancellation, SettingsIndex.rememberMacAudio,
                      SettingsIndex.clickCoordinates, SettingsIndex.helperKeys, SettingsIndex.terminalCommands,
                      SettingsIndex.backgroundMode, SettingsIndex.browserCDP, LocalClickModelSlot.model] {
            XCTAssertTrue(entry.isAdvanced, entry.title)
        }
        // "Local or custom" is a provider now, not a switch under Show advanced.
        XCTAssertFalse(SettingsIndex.customEndpoint.isAdvanced)
        XCTAssertFalse(SettingsIndex.wakePhrase.isAdvanced)
        XCTAssertFalse(SettingsIndex.apiKey.isAdvanced)
        XCTAssertFalse(SettingsIndex.hiddenApps.isAdvanced)
    }

    // MARK: - Navigator

    @MainActor
    func testRevealOpensPageAdvancedAndScrollTarget() {
        let navigator = SettingsNavigator()
        navigator.reveal(SettingsIndex.echoCancellation)
        XCTAssertEqual(navigator.page, .voice)
        XCTAssertTrue(navigator.isAdvancedExpanded(.voice))
        XCTAssertEqual(navigator.scrollTarget, SettingsIndex.echoCancellation.id)
        XCTAssertEqual(navigator.highlightedID, SettingsIndex.echoCancellation.id)
        XCTAssertEqual(navigator.sidebarSelection, .result(SettingsIndex.echoCancellation.id))

        navigator.reveal(SettingsIndex.wakePhrase)
        XCTAssertEqual(navigator.page, .voice)
        XCTAssertTrue(navigator.isAdvancedExpanded(.voice), "revealing a common setting leaves advanced as it was")

        navigator.select(.page(.about))
        XCTAssertEqual(navigator.page, .about)
        XCTAssertEqual(navigator.sidebarSelection, .page(.about))
    }

    @MainActor
    func testClearingSearchSelectsTheCurrentPage() {
        let navigator = SettingsNavigator()
        navigator.searchText = "ollama"
        navigator.select(.result(SettingsIndex.customEndpoint.id))
        XCTAssertEqual(navigator.page, .modelAndKeys)
        navigator.searchText = ""
        navigator.searchChanged()
        XCTAssertEqual(navigator.sidebarSelection, .page(.modelAndKeys))
    }

    // MARK: - Local model sizes

    func testSizeOnDiskAddsUpFilesInAFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("benson-size-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("weights"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(count: 10_000).write(to: dir.appendingPathComponent("a.bin"))
        try Data(count: 50_000).write(to: dir.appendingPathComponent("weights/b.bin"))

        let size = LocalModelDisk.sizeOnDisk(at: dir)
        XCTAssertGreaterThanOrEqual(size, 60_000)
        XCTAssertLessThan(size, 200_000)
        XCTAssertGreaterThanOrEqual(LocalModelDisk.sizeOnDisk(at: dir.appendingPathComponent("a.bin")), 10_000)
        XCTAssertEqual(LocalModelDisk.sizeOnDisk(at: dir.appendingPathComponent("missing")), 0)
        XCTAssertEqual(LocalModelDisk.sizeOnDisk(at: nil), 0)
    }

    func testLocalModelsPointAtDistinctLocations() {
        let urls = LocalModelKind.allCases.compactMap(\.location).map(\.standardizedFileURL.path)
        XCTAssertEqual(urls.count, LocalModelKind.allCases.count)
        XCTAssertEqual(urls.count, Set(urls).count, "two models would share one delete target")
    }

    func testClickModelSlotIsFilledIn() {
        XCTAssertTrue(LocalClickModelSlot.isAvailable)
        XCTAssertEqual(LocalClickModelSlot.searchEntries.map(\.page), [.localModels])
        XCTAssertEqual(LocalClickModelSlot.creditLine, LocalClickModelInfo.credit)
        XCTAssertTrue(SettingsSearch.results(for: "swooplet").contains(LocalClickModelSlot.model))
        XCTAssertTrue(SettingsSearch.results(for: "all clicks").isEmpty, "the all-clicks comparison is a developer key")
    }
}
