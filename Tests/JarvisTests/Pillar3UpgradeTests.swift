import CoreGraphics
import Foundation
import XCTest
@testable import JarvisCore

final class Pillar3UpgradeTests: XCTestCase {

    // MARK: - 3.1 Expanded Direct Search URLs & Local Reflex Cascade

    func testExpandedDirectSearchURLs() {
        XCTAssertEqual(
            JarvisOrchestrator.resolveDirectSearchURL(from: "go to YouTube and search lofi beats")?.absoluteString,
            "https://www.youtube.com/results?search_query=lofi%20beats"
        )
        XCTAssertEqual(
            JarvisOrchestrator.resolveDirectSearchURL(from: "open YouTube and play jazz piano")?.absoluteString,
            "https://www.youtube.com/results?search_query=jazz%20piano"
        )
        XCTAssertEqual(
            JarvisOrchestrator.resolveDirectSearchURL(from: "open Amazon and search mechanical keyboard")?.absoluteString,
            "https://www.amazon.com/s?k=mechanical%20keyboard"
        )
        XCTAssertEqual(
            JarvisOrchestrator.resolveDirectSearchURL(from: "go to GitHub and search swift audio")?.absoluteString,
            "https://github.com/search?q=swift%20audio"
        )
        XCTAssertEqual(
            JarvisOrchestrator.resolveDirectSearchURL(from: "search Wikipedia for Ada Lovelace")?.absoluteString,
            "https://en.wikipedia.org/w/index.php?search=Ada%20Lovelace"
        )
    }

    // MARK: - 3.2 Thinking Policy: OFF on 1-step, Light ONLY on Multi-Step / Retry / Stuck

    func testThinkingPolicyOffForSingleStepAndLightOnlyForMultiStepOrRecovery() {
        // Simple one-step command: thinking stays OFF (.lowest).
        XCTAssertEqual(
            JarvisOrchestrator.effectiveEffortForTurn(
                configured: .lowest,
                repetitionRecovery: false,
                autoEffortBump: true,
                unchangedStreak: 0,
                recoveryCount: 0,
                isMultiStepTask: false
            ),
            .lowest
        )
        // Multi-step task: light thinking (.low) only.
        XCTAssertEqual(
            JarvisOrchestrator.effectiveEffortForTurn(
                configured: .lowest,
                repetitionRecovery: false,
                autoEffortBump: true,
                unchangedStreak: 0,
                recoveryCount: 0,
                isMultiStepTask: true
            ),
            .low
        )
        // Stuck/recovery turn: bumps to .medium.
        XCTAssertEqual(
            JarvisOrchestrator.effectiveEffortForTurn(
                configured: .lowest,
                repetitionRecovery: true,
                autoEffortBump: true,
                unchangedStreak: 2,
                recoveryCount: 1,
                isMultiStepTask: false
            ),
            .medium
        )
    }

    // MARK: - 3.3 Saved Skills (Auto Skills OFF by Default, Per-Skill Switch Only)

    func testSavedSkillDefaultsToUseAutomaticallyFalseAndRequiresExplicitOptIn() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("benson-skills-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = SkillStore(fileURL: tmp)

        let steps = [
            SemanticStep(op: "open_app", target: "Mail"),
            SemanticStep(op: "open_app", target: "Calendar")
        ]
        let saved = try XCTUnwrap(store.saveSkill(name: "morning check", steps: steps))
        XCTAssertFalse(saved.useAutomatically, "Every new skill MUST default to useAutomatically = false")

        // Explicit lookup works by name even when useAutomatically == false.
        XCTAssertEqual(store.lookupByName("morning check")?.id, saved.id)

        // Auto-match MUST return nil while useAutomatically == false!
        XCTAssertNil(store.autoMatch(command: "morning check"))
        XCTAssertNil(store.autoMatch(command: "do my morning check"))

        // Opting IN on that specific skill allows autoMatch.
        let enabled = try XCTUnwrap(store.setUseAutomatically(name: "morning check", enabled: true))
        XCTAssertTrue(enabled.useAutomatically)
        XCTAssertEqual(store.autoMatch(command: "do my morning check")?.id, saved.id)

        // Reloading from disk preserves per-skill useAutomatically and steps.
        let reloaded = SkillStore(fileURL: tmp)
        XCTAssertEqual(reloaded.lookupByName("morning check")?.useAutomatically, true)
        XCTAssertEqual(reloaded.lookupByName("morning check")?.steps, steps)

        // Repeated failures flag the skill and disable autoMatch until reviewed.
        _ = store.recordFailure(id: saved.id)
        _ = store.recordFailure(id: saved.id)
        let flagged = try XCTUnwrap(store.recordFailure(id: saved.id))
        XCTAssertTrue(flagged.flaggedNeedsReview)
        XCTAssertNil(store.autoMatch(command: "morning check"), "Flagged failing skill must not auto-trigger")
    }

    func testSkillVoiceCommandParsing() {
        let names = ["morning check"]
        XCTAssertNil(SkillLanguage.parse("save that as morning check", names: names), "Making a skill needs the word skill")
        XCTAssertEqual(SkillLanguage.parse("turn what we just did into a skill called daily triage", names: names), .save(name: "daily triage", scope: .recent))
        XCTAssertEqual(SkillLanguage.parse("run morning check", names: names), .run("morning check"))
        XCTAssertEqual(SkillLanguage.parse("delete skill morning check", names: names), .delete("morning check", sure: true))
        XCTAssertEqual(SkillLanguage.parse("enable automatic skill morning check", names: names), .automatic("morning check", enabled: true))
        XCTAssertEqual(SkillLanguage.parse("disable automatic skill morning check", names: names), .automatic("morning check", enabled: false))
        XCTAssertEqual(SkillLanguage.parse("list my skills", names: names), .list)
    }

    func testSemanticStepConversionDropsFragilePixelOnlyClicks() {
        XCTAssertNil(SemanticStep.from(action: ActionStep(op: "click", x: 120, y: 340)))
        let named = SemanticStep.from(action: ActionStep(op: "click", x: 120, y: 340, label: "Compose"))
        XCTAssertEqual(named?.op, "press")
        XCTAssertEqual(named?.label, "Compose")
        XCTAssertEqual(named?.toActionStep().op, "press")
    }

    // MARK: - 3.1 / 5.4 Visual Disambiguation & On-Demand Element Hints

    func testElementHintOverlayAndVoiceSelectionParsers() {
        XCTAssertEqual(ElementHintSession.parseOverlayTrigger("show numbers"), .showNumbers)
        XCTAssertEqual(ElementHintSession.parseOverlayTrigger("numbers"), .showNumbers)
        XCTAssertEqual(ElementHintSession.parseOverlayTrigger("hide numbers"), .hideNumbers)
        XCTAssertNil(ElementHintSession.parseOverlayTrigger("open Safari"))

        // Disambiguation mode accepts bare spoken numbers and ordinals.
        XCTAssertEqual(
            ElementHintSession.parseVoiceSelection("2", maxNumber: 5, mode: .disambiguation(query: "Edit")),
            .select(2)
        )
        XCTAssertEqual(
            ElementHintSession.parseVoiceSelection("second", maxNumber: 5, mode: .disambiguation(query: "Edit")),
            .select(2)
        )
        XCTAssertEqual(
            ElementHintSession.parseVoiceSelection("cancel", maxNumber: 5, mode: .disambiguation(query: "Edit")),
            .dismiss
        )
        XCTAssertNil(
            ElementHintSession.parseVoiceSelection("9", maxNumber: 5, mode: .disambiguation(query: "Edit"))
        )

        // On-demand numbers mode supports "click 7" and "drag 4 to 9".
        XCTAssertEqual(
            ElementHintSession.parseVoiceSelection("click 7", maxNumber: 12, mode: .onDemandNumbers),
            .select(7)
        )
        XCTAssertEqual(
            ElementHintSession.parseVoiceSelection("drag 4 to 9", maxNumber: 12, mode: .onDemandNumbers),
            .drag(from: 4, to: 9)
        )
    }
}
