import Foundation
import XCTest
@testable import JarvisCore

final class Pillar5UpgradeTests: XCTestCase {

    // MARK: - 5.2 Preemptive Interrupt Reflex & TTS Barge-In Tail

    /// A partial "never mind", "cancel that" or "undo that" may still go on ("never mind, the other one"): only a
    /// final transcript stops or undoes on it, so a correction still re-plans through the voice hold. "stop" acts
    /// on the first partial that says it, as before.
    func testCancelAndUndoPhrasesWaitForTheFinalTranscript() {
        for phrase in ["never mind", "cancel that", "nevermind"] {
            XCTAssertNil(WakeAndSTTManager.earlyInterruptReflex(
                for: phrase, phase: .acting, isLiveDictating: false, canUndoLastTask: false, wakeWord: "benson", isFinal: false
            ), phrase)
            XCTAssertEqual(WakeAndSTTManager.earlyInterruptReflex(
                for: phrase, phase: .acting, isLiveDictating: false, canUndoLastTask: false, wakeWord: "benson", isFinal: true
            ), .stop, phrase)
            XCTAssertTrue(VoiceHoldPolicy.startsLikeCorrection(phrase + " the other one"), "the voice hold takes it")
        }
        XCTAssertNil(WakeAndSTTManager.earlyInterruptReflex(
            for: "undo that", phase: .listening, isLiveDictating: false, canUndoLastTask: true, wakeWord: "benson", isFinal: false
        ))
        XCTAssertEqual(WakeAndSTTManager.earlyInterruptReflex(
            for: "stop", phase: .acting, isLiveDictating: false, canUndoLastTask: false, wakeWord: "benson", isFinal: false
        ), .stop)
    }

    func testEarlyInterruptReflexCatchesStopCancelThatAndAuthenticatedUndoSafely() {
        // Explicit stop & multi-word cancel phrases abort immediately while working
        XCTAssertEqual(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "stop",
                phase: .acting,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            ),
            .stop
        )
        XCTAssertEqual(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "cancel that",
                phase: .acting,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            ),
            .stop
        )
        XCTAssertEqual(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "never mind",
                phase: .thinking,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            ),
            .stop
        )

        // VoiceHoldPolicy protection: "wait", "hold on", and bare partial "cancel" NEVER abort!
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "wait",
                phase: .acting,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            )
        )
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "benson wait",
                phase: .thinking,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            )
        )
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "hold on",
                phase: .acting,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            )
        )
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "cancel",
                phase: .acting,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            )
        )

        // Undo protection: NEVER fire unauthenticated while sleeping (or on bare "undo")
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "undo",
                phase: .sleeping,
                isLiveDictating: false,
                canUndoLastTask: true,
                wakeWord: "benson"
            )
        )
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "undo that",
                phase: .sleeping,
                isLiveDictating: false,
                canUndoLastTask: true,
                wakeWord: "benson"
            )
        )
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "undo",
                phase: .listening,
                isLiveDictating: false,
                canUndoLastTask: true,
                wakeWord: "benson"
            )
        )
        // Wake-addressed "benson undo that" (sleeping) or open-mic "undo that" (listening) succeeds!
        XCTAssertEqual(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "benson undo that",
                phase: .sleeping,
                isLiveDictating: false,
                canUndoLastTask: true,
                wakeWord: "benson"
            ),
            .undo
        )
        XCTAssertEqual(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "undo that",
                phase: .listening,
                isLiveDictating: false,
                canUndoLastTask: true,
                wakeWord: "benson"
            ),
            .undo
        )

        // False-positive guards
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "click the stop button",
                phase: .acting,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            )
        )
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "wait for the page to load",
                phase: .acting,
                isLiveDictating: false,
                canUndoLastTask: false,
                wakeWord: "benson"
            )
        )
        XCTAssertNil(
            WakeAndSTTManager.earlyInterruptReflex(
                for: "stop",
                phase: .acting,
                isLiveDictating: true,
                canUndoLastTask: false,
                wakeWord: "benson"
            )
        )
    }

    func testTTSPostPlaybackTailDropsToZeroWithAECOrVQE() {
        XCTAssertEqual(DarianTTSPlayer.postPlaybackMuteTailMs(didPlayAudio: true, usingBargeInAEC: true, vqeActive: false), 0)
        XCTAssertEqual(DarianTTSPlayer.postPlaybackMuteTailMs(didPlayAudio: true, usingBargeInAEC: false, vqeActive: true), 0)
        XCTAssertEqual(DarianTTSPlayer.postPlaybackMuteTailMs(didPlayAudio: false, usingBargeInAEC: false, vqeActive: false), 0)
        XCTAssertEqual(DarianTTSPlayer.postPlaybackMuteTailMs(didPlayAudio: true, usingBargeInAEC: false, vqeActive: false), 360)
    }

    func testStructuredSupersedingSteeringPromptCarriesPriorGoalAndCompletedSteps() {
        var ledger = TaskStateLedger(goal: "open Gmail and email Bob")
        ledger.recordExecution(
            actions: [ActionStep(op: "open_url", url: "https://mail.google.com")],
            resultLines: ["OK open_url: Opened Gmail"],
            stateFingerprint: "chrome|gmail",
            turn: 1
        )
        ledger.applySteering("actually email Sarah instead", supersedesPlan: true)
        let prompt = ledger.supersedingRedirectPrompt(newRedirect: "actually email Sarah instead")
        XCTAssertTrue(prompt.contains("prior_goal: open Gmail and email Bob"))
        XCTAssertTrue(prompt.contains("completed_steps:"))
        XCTAssertTrue(prompt.contains("user_redirect_superseding_plan: actually email Sarah instead"))
    }

    // MARK: - 5.3 Screen-Grounded Dynamic ASR Entity Snapping & Parakeet v2 Default

    func testParakeetDefaultRemainsEnglishV2() {
        let choice = ParakeetLocalSTT.resolveDefaultChoice(
            savedRaw: nil,
            hasV2Cached: false,
            hasUltraCached: false,
            preferredLanguage: "en-US"
        )
        XCTAssertEqual(choice, .englishV2)
    }

    func testScreenEntitySnapperFixesSplitAndPhoneticMishearingsInUnder2ms() {
        let entities = ScreenEntitySnapper.extractEntities(
            axTitles: ["Supabase", "Vercel", "Billing address", "GitHub", "Preview"],
            windowTitle: "Linear - Sprint Board",
            tabTitles: ["Anthropic Console"],
            memorySnippet: "User works closely with Sarah Chen on Benson."
        )
        XCTAssertTrue(entities.contains("Supabase"))
        XCTAssertTrue(entities.contains("Sarah Chen"))

        // Split brand name ("Supa base" -> "Supabase")
        let s1 = ScreenEntitySnapper.snap("click Supa base", entities: entities)
        XCTAssertEqual(s1.text, "click Supabase")
        XCTAssertTrue(s1.didSnap)

        // Phonetic split ("Ver sell" -> "Vercel")
        let s2 = ScreenEntitySnapper.snap("open Ver sell", entities: entities)
        XCTAssertEqual(s2.text, "open Vercel")

        // Two-word proper name from memory.md ("Sara Chan" -> "Sarah Chen")
        let s3 = ScreenEntitySnapper.snap("email Sara Chan about the release", entities: entities)
        XCTAssertEqual(s3.text, "email Sarah Chen about the release")

        // Single-char fuzzy slip ("Githab" -> "GitHub")
        let s4 = ScreenEntitySnapper.snap("open Githab", entities: entities)
        XCTAssertEqual(s4.text, "open GitHub")

        // Never corrupt normal English commands!
        let s5 = ScreenEntitySnapper.snap("open settings and scroll down", entities: entities)
        XCTAssertEqual(s5.text, "open settings and scroll down")
        XCTAssertFalse(s5.didSnap)
    }

    /// Ordinary words stay as they were said, whatever ordinary labels are on screen.
    func testOrdinaryWordsAreNeverTurnedIntoOrdinaryLabels() {
        let labels = [
            "Follow", "Following", "Post", "Posts", "Repost", "Quote", "Likes", "Bookmarks", "Share", "Explore", "Notifications",
            "Premium", "Articles", "Profile", "Billing", "Usage", "Sessions", "Builds", "Library", "Archive", "Inbox", "Drafts",
            "Sent", "Trash", "Account", "Privacy", "Security", "Network", "Display", "Sound", "Battery", "Keyboard", "Release",
            "Issues", "Actions", "Projects", "Insights", "Latest", "Comments", "Subscribe", "Shorts", "History", "Playlists"
        ]
        let words = """
        full fuel fall fellow pillow past pest paste boast host coat court lakes looks lacks books shore chair sharp explain \
        expire motion ration particles prefer proud bowling building usual season lesson bills liberty active index box draft \
        craft scent cent cash count county private secure networks display played send sand better buttery keys board relief \
        realise issue tissue action auction product reject incident latte least comment command describe short shirts shots \
        story hist play lists screen month desktop weather dinner lounge picture
        """.split(whereSeparator: \.isWhitespace).map(String.init)
        let entities = ScreenEntitySnapper.extractEntities(axTitles: labels)
        var wrong: [String] = []
        for word in words {
            let said = "you should make it \(word) again"
            let result = ScreenEntitySnapper.snap(said, entities: entities)
            if result.didSnap { wrong.append("\(word) -> \(result.replacements.map(\.to))") }
        }
        XCTAssertTrue(wrong.isEmpty, "\(wrong)")
        XCTAssertEqual(ScreenEntitySnapper.snap("You should exit full screen.", entities: entities).text, "You should exit full screen.")
        // Without the dictionary many of them would change, so this is what keeps them.
        let without = words.filter { ScreenEntitySnapper.snap("make it \($0) again", entities: entities, isWord: { _ in false }).didSnap }
        print("changed without the dictionary: \(without)")
        XCTAssertTrue(without.contains("full"))
        // Names and slips of the ear are still put right, and so is a word split in two.
        let names = ScreenEntitySnapper.extractEntities(axTitles: ["Supabase", "Figma", "Bookmarks", "Kubernetes"])
        XCTAssertEqual(ScreenEntitySnapper.snap("click supa base", entities: names).text, "click Supabase")
        XCTAssertEqual(ScreenEntitySnapper.snap("click figma", entities: names).text.lowercased(), "click figma")
        XCTAssertEqual(ScreenEntitySnapper.snap("click on book marks", entities: names).text, "click on Bookmarks")
        XCTAssertEqual(ScreenEntitySnapper.snap("click on cubernetes", entities: names).text, "click on Kubernetes")
    }

    // MARK: - 5.5 Multi-Word Smart Dictation Self-Correction & Structural Text Editing

    func testSmartDictationMultiWordClauseSelfCorrection() {
        // Multi-word phrase replaced via anchor match ("at ... no I meant at ...")
        XCTAssertEqual(
            SmartDictationCleaner.clean("let's meet at the coffee shop on Tuesday no I meant at the office on Wednesday"),
            "Let's meet at the office on Wednesday."
        )
        // Multi-word phrase replaced via clause pivot ("wait make that ...")
        XCTAssertEqual(
            SmartDictationCleaner.clean("send the report to Bob Smith no I meant Sarah Chen"),
            "Send the report to Sarah Chen."
        )
        // "actually scratch that" resets current clause while keeping prior sentence
        XCTAssertEqual(
            SmartDictationCleaner.clean("Hi team. Let's ship Tuesday actually scratch that let's ship Friday"),
            "Hi team. Let's ship Friday."
        )
        // Hands-free dictation parser triggers cleanly on explicit dictate/type without hijacking generative prompts
        XCTAssertEqual(JarvisOrchestrator.parseHandsFreeDictation(from: "dictate um see you at 3pm"), "um see you at 3pm")
        XCTAssertEqual(JarvisOrchestrator.parseHandsFreeDictation(from: "type hello world"), "hello world")
        XCTAssertNil(JarvisOrchestrator.parseHandsFreeDictation(from: "type in the chat hello"))
        XCTAssertNil(JarvisOrchestrator.parseHandsFreeDictation(from: "type hello and press enter"))
        XCTAssertNil(JarvisOrchestrator.parseHandsFreeDictation(from: "write an email to Sarah"))
    }

    func testTextEditingGrammarParsesAndAppliesAllStructuralEdits() {
        // 1. Replace / change
        let r1 = TextEditingGrammar.parse("change tomorrow to Friday")
        XCTAssertEqual(r1, .replace(target: "tomorrow", replacement: "Friday"))
        let b1 = TextEditingGrammar.apply(r1!, to: "Let's meet tomorrow at noon.")
        XCTAssertEqual(b1?.updatedText, "Let's meet Friday at noon.")

        // Preserves capitalization on sentence-initial replacement
        let r1b = TextEditingGrammar.parse("replace hello with hi")
        let b1b = TextEditingGrammar.apply(r1b!, to: "Hello everyone.")
        XCTAssertEqual(b1b?.updatedText, "Hi everyone.")

        // 2. Delete last word / last N words / last sentence / phrase
        XCTAssertEqual(TextEditingGrammar.parse("delete last word"), .deleteLastWord(count: 1))
        let b2 = TextEditingGrammar.apply(.deleteLastWord(count: 1), to: "Hello world again")
        XCTAssertEqual(b2?.updatedText, "Hello world")

        XCTAssertEqual(TextEditingGrammar.parse("delete last two words"), .deleteLastWord(count: 2))
        let b2b = TextEditingGrammar.apply(.deleteLastWord(count: 2), to: "One two three four")
        XCTAssertEqual(b2b?.updatedText, "One two")

        XCTAssertEqual(TextEditingGrammar.parse("delete last sentence"), .deleteLastSentence)
        let b3 = TextEditingGrammar.apply(.deleteLastSentence, to: "First sentence. Second bad sentence.")
        XCTAssertEqual(b3?.updatedText, "First sentence.")

        XCTAssertEqual(TextEditingGrammar.parse("delete actually"), .deletePhrase(target: "actually"))
        let b4 = TextEditingGrammar.apply(.deletePhrase(target: "actually"), to: "We actually shipped it.")
        XCTAssertEqual(b4?.updatedText, "We shipped it.")

        // Guard: does NOT parse "delete this file" as text phrase deletion
        XCTAssertNil(TextEditingGrammar.parse("delete this file"))

        // 3. Select phrase & select all
        let s1 = TextEditingGrammar.parse("select Friday")
        XCTAssertEqual(s1, .selectPhrase(target: "Friday"))
        let bs1 = TextEditingGrammar.apply(s1!, to: "See you Friday morning")
        XCTAssertEqual(bs1?.didModifyText, false)
        XCTAssertEqual(bs1?.newSelectionUTF16, NSRange(location: 8, length: 6))

        XCTAssertEqual(TextEditingGrammar.parse("select all"), .selectAll)
        let bs2 = TextEditingGrammar.apply(.selectAll, to: "Hello world")
        XCTAssertEqual(bs2?.newSelectionUTF16, NSRange(location: 0, length: 11))

        // 4. Insert before / insert after
        let i1 = TextEditingGrammar.parse("insert very before fast")
        XCTAssertEqual(i1, .insertBefore(text: "very", anchor: "fast"))
        XCTAssertEqual(TextEditingGrammar.apply(i1!, to: "Benson is fast.")?.updatedText, "Benson is very fast.")

        let i2 = TextEditingGrammar.parse("insert today after launch")
        XCTAssertEqual(i2, .insertAfter(text: "today", anchor: "launch"))
        XCTAssertEqual(TextEditingGrammar.apply(i2!, to: "We launch at 5pm.")?.updatedText, "We launch today at 5pm.")

        // 5. Capitalize & uppercase
        let c1 = TextEditingGrammar.parse("capitalize benson")
        XCTAssertEqual(c1, .capitalize(target: "benson", allCaps: false))
        XCTAssertEqual(TextEditingGrammar.apply(c1!, to: "hello benson")?.updatedText, "hello Benson")

        let c2 = TextEditingGrammar.parse("uppercase urgent")
        XCTAssertEqual(c2, .capitalize(target: "urgent", allCaps: true))
        XCTAssertEqual(TextEditingGrammar.apply(c2!, to: "This is urgent.")?.updatedText, "This is URGENT.")

        // 6. New line & new paragraph
        XCTAssertEqual(TextEditingGrammar.parse("new line"), .newLine)
        XCTAssertEqual(TextEditingGrammar.apply(.newLine, to: "Line one")?.updatedText, "Line one\n")

        XCTAssertEqual(TextEditingGrammar.parse("new paragraph"), .newParagraph)
        XCTAssertEqual(TextEditingGrammar.apply(.newParagraph, to: "Para one.")?.updatedText, "Para one.\n\n")
    }
}
