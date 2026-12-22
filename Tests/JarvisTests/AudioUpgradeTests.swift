import AVFoundation
import Foundation
import os
import XCTest
@testable import JarvisCore

final class AudioUpgradeTests: XCTestCase {

    // MARK: - 1. Tri-State TranscriptionOutcome and the Apple language fallback

    func testTranscriptionOutcomeCases() {
        // Explicit Equatable / Sendable case distinction
        XCTAssertEqual(TranscriptionOutcome.text("open Safari", latencyMs: 120), .text("open Safari", latencyMs: 120))
        XCTAssertNotEqual(TranscriptionOutcome.emptySilence(latencyMs: 80), .unavailable)
        XCTAssertNotEqual(TranscriptionOutcome.emptySilence(latencyMs: 80), .text("", latencyMs: 80))
    }

    func testAppleCommandTranscriberIsUnavailableForTooShortAudio() async {
        let tooShort = await AppleSpeechCommandTranscriber.transcribeOutcome(
            pcm16k: [Int16](repeating: 100, count: 100),
            localeIdentifier: "ja-JP",
            contextualStrings: ["Benson"]
        )
        XCTAssertEqual(tooShort, .unavailable)
    }

    // MARK: - 2. Wake-Word Recall (b/p Sound Class & Gated Near-Misses)

    func testBilabialSoundClassAndGatedWakeNearMisses() {
        // b/p initial sound class groups voiced/unvoiced bilabial stops for fuzzy matching
        XCTAssertTrue(WakeAndSTTManager.matchesWakeToken("pensen", wakeWord: "benson"))
        XCTAssertTrue(WakeAndSTTManager.matchesWakeToken("parker", wakeWord: "barker"))

        // Common English word "pension" stays blocked from false-waking "benson"
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "check my pension plan", wakeWord: "benson"))

        // Phonetic near-misses match ONLY when immediately preceded by a vocative greeting
        // (hey, yo, ok, okay) or immediately followed by a core action verb
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "hey penson open youtube", wakeWord: "benson"),
            "open youtube"
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "ok penson", wakeWord: "benson"),
            ""
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "vincent open youtube", wakeWord: "benson"),
            "open youtube"
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "yo jensen scroll down", wakeWord: "benson"),
            "scroll down"
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "okay hanson pause", wakeWord: "benson"),
            "pause"
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "hanson, close tab", wakeWord: "benson"),
            "close tab"
        )

        // Expanded gated near-misses, greetings, action verbs & "can/could/would you"
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "hey incent", wakeWord: "benson"),
            ""
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "hi enson, check flights", wakeWord: "benson"),
            "check flights"
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "incent, can you annotate the page", wakeWord: "benson"),
            "can you annotate the page"
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(in: "venson, check my email", wakeWord: "benson"),
            "check my email"
        )
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "incent", wakeWord: "benson"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "vincent can drive", wakeWord: "benson"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "the incentive open now", wakeWord: "benson"))

        // Ungated mentions & sentence-boundary-separated vocatives remain strictly nil
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "vincent went home", wakeWord: "benson"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "penson went home", wakeWord: "benson"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "jensen called earlier", wakeWord: "benson"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "hanson brothers band", wakeWord: "benson"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "okay. vincent went home", wakeWord: "benson"))

        // Existing anti-false-positive phrases stay strictly nil
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "please check earlier now", wakeWord: "Eleanor"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "check the drivers window", wakeWord: "Jarvis"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "check the office window", wakeWord: "Jarvis"))
        XCTAssertNil(WakeAndSTTManager.extractAfterWakeWord(in: "check the service window", wakeWord: "Jarvis"))
    }

    // MARK: - 3. Earlybird Dormant Wake Bias Tokenizer Helper

    func testEarlybirdTokenizerWakeBiasTokenIDs() {
        let tokenizer = EarlybirdTokenizer(idToToken: [
            "<unk>", "<s>", "</s>", "▁benson", "▁Ben", "son", "▁b", "s", "<0x42>", "▁open"
        ])
        let ids = tokenizer.wakeBiasTokenIDs(for: "Benson")
        XCTAssertTrue(ids.contains(3))
        XCTAssertTrue(ids.contains(4))
        XCTAssertTrue(ids.contains(5))
        XCTAssertFalse(ids.contains(0))
        XCTAssertFalse(ids.contains(1))
        XCTAssertFalse(ids.contains(2))
        XCTAssertFalse(ids.contains(6)) // single-letter piece skipped
        XCTAssertFalse(ids.contains(7)) // single-letter piece skipped
        XCTAssertFalse(ids.contains(8)) // byte fallback skipped
        XCTAssertFalse(ids.contains(9))
        XCTAssertTrue(tokenizer.wakeBiasTokenIDs(for: "   ").isEmpty)
        XCTAssertEqual(EarlybirdStream.dormantWakeLogitBias, 1.65, accuracy: 0.0001)
    }

    // MARK: - 4. SoundCuePlayer Cues

    func testSoundCuePlayerIncludesNewEarconCases() {
        let allCues = Set(SoundCuePlayer.Cue.allCases)
        let expected: Set<SoundCuePlayer.Cue> = [.wake, .done, .confirm, .abort, .noted, .sleep, .tick, .error, .sessionClosed]
        XCTAssertEqual(allCues, expected)
    }

    // MARK: - 5. SmartTurnController Trusted Redirect Host Allowlist & SHA-256

    func testSmartTurnTrustedDownloadURLAndSHA256Verification() throws {
        let allowed = [
            "https://huggingface.co/aufklarer/Smart-Turn-v3.2-CoreML/resolve/main/smart_turn.mlmodelc/model.mil",
            "https://cdn-lfs.huggingface.co/repos/abc/weight.bin",
            "https://cdn-lfs-us-1.huggingface.co/repos/abc/weight.bin",
            "https://cdn-lfs.hf.co/repos/abc/weight.bin",
            "https://cas-bridge.xethub.hf.co/xet-bridge-us/abc",
            "https://hf.co/aufklarer/Smart-Turn-v3.2-CoreML"
        ]
        for raw in allowed {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(SmartTurnController.isTrustedDownloadURL(url), "Expected trusted URL: \(raw)")
        }

        let rejected = [
            "http://huggingface.co/aufklarer/Smart-Turn-v3.2-CoreML",
            "https://evilhuggingface.co/weight.bin",
            "https://huggingface.co.evil.com/weight.bin",
            "https://evilhf.co/weight.bin",
            "https://example.com/weight.bin",
            "https://huggingface.co./weight.bin",
            "https://user:pass@huggingface.co/weight.bin",
            "https://huggingface.co:8443/weight.bin",
            "file:///tmp/weight.bin"
        ]
        for raw in rejected {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertFalse(SmartTurnController.isTrustedDownloadURL(url), "Expected rejected URL: \(raw)")
        }
        XCTAssertFalse(SmartTurnController.isTrustedDownloadURL(nil))
        XCTAssertEqual(SmartTurnController.modelFileURLs.count, 4)
        XCTAssertEqual(SmartTurnController.pinnedRevision, "75f069717f500947195fa1945c46ddb472559cff")
        XCTAssertTrue(SmartTurnController.requireVerifiedSHA256)
        XCTAssertTrue(SmartTurnController.modelRelativeFiles.allSatisfy {
            SmartTurnController.expectedFileSHA256s[$0]?.count == 64
        })

        // SHA-256 helper: matches valid digest, fails closed on mismatch, handles unpinned flag
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart-turn-sha-test-\(UUID().uuidString).bin")
        try Data("abc".utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let abcDigest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertEqual(try SmartTurnController.sha256Hex(ofFileAt: tmp), abcDigest)
        XCTAssertTrue(try SmartTurnController.verifyFileSHA256(
            at: tmp,
            relativePath: "model.mil",
            expectedDigests: ["model.mil": abcDigest],
            requirePinned: true
        ))
        XCTAssertThrowsError(try SmartTurnController.verifyFileSHA256(
            at: tmp,
            relativePath: "model.mil",
            expectedDigests: ["model.mil": String(repeating: "0", count: 64)],
            requirePinned: false
        ))
        XCTAssertFalse(try SmartTurnController.verifyFileSHA256(
            at: tmp,
            relativePath: "model.mil",
            expectedDigests: ["model.mil": ""],
            requirePinned: false
        ))
        XCTAssertThrowsError(try SmartTurnController.verifyFileSHA256(
            at: tmp,
            relativePath: "model.mil",
            expectedDigests: ["model.mil": ""],
            requirePinned: true
        ))
    }

    // MARK: - 6. ParakeetLocalSTT Window-Title Vocabulary & Darian PCM Conversion

    /// The bundled Smart Turn model is exactly the pinned upstream revision.
    func testBundledSmartTurnModelMatchesThePinnedRevision() throws {
        let folder = SmartTurnController.repoModelDirectory.deletingLastPathComponent()
        for rel in SmartTurnController.modelRelativeFiles {
            XCTAssertTrue(
                try SmartTurnController.verifyFileSHA256(at: folder.appendingPathComponent(rel), relativePath: rel),
                "\(rel) must match the pinned SHA-256"
            )
        }
        XCTAssertNotNil(SmartTurnController.modelURL(), "debug builds load the repo copy")
    }

    /// Smart Turn only ever shortens the wait: on finished-looking commands of five or more words, never
    /// after a connector word, and never on short utterances ("what is this", "volume up").
    func testSmartTurnEndpointPolicyOnlyShortensTheWait() {
        // A confident verdict on a finished five-word command shortens the wait.
        XCTAssertEqual(SmartTurnController.targetSilenceMs(baseMs: 460, probability: 0.95, partial: "search youtube for lofi beats"), 160)
        XCTAssertEqual(SmartTurnController.targetSilenceMs(baseMs: 460, probability: 0.6, partial: "search youtube for lofi beats"), 260)
        // A low verdict never makes Benson wait longer than the text timing.
        XCTAssertEqual(SmartTurnController.targetSilenceMs(baseMs: 460, probability: 0.1, partial: "find flights to lisbon leaving"), 460)
        // After "to", "the" or "and" the text timing's long hold always stands.
        XCTAssertFalse(SmartTurnController.judges(partial: "send a message to sarah and"))
        XCTAssertEqual(SmartTurnController.targetSilenceMs(baseMs: 2200, probability: 0.99, partial: "send a message to sarah and"), 2200)
        XCTAssertEqual(SmartTurnController.targetSilenceMs(baseMs: 2200, probability: 0.99, partial: "email the report to my"), 2200)
        // Under five words the text timing decides alone.
        XCTAssertFalse(SmartTurnController.judges(partial: "what does that mean"))
        XCTAssertEqual(SmartTurnController.targetSilenceMs(baseMs: 540, probability: 0.05, partial: "what is this"), 540)
        XCTAssertEqual(SmartTurnController.targetSilenceMs(baseMs: 300, probability: 0.99, partial: "volume up"), 300)
    }

    func testParakeetWindowTitleVocabularyExtraction() {
        let title = "ZebraProject — WakeAndSTTManager.swift · API HTTP JSON Home Settings Inbox — Kenvero — Brave"
        let terms = ParakeetLocalSTT.extractWindowTitleTerms(from: title)
        XCTAssertEqual(terms, ["Kenvero", "WakeAndSTTManager", "ZebraProject"])

        // Secret tokens, stopwords, short all-caps acronyms, and blocked words are omitted; deduplicated & sorted
        let secretTitle = "AcmeCorp acmecorp Password API key " + "sk-ant-" + "api03-abcdefghijklmnop123456 9f86d081884c"
        let secretTerms = ParakeetLocalSTT.extractWindowTitleTerms(from: secretTitle)
        XCTAssertEqual(secretTerms, ["AcmeCorp"])

        // Capped at 10 sorted terms
        let manyTitle = "Mike Lima Kilo Juliet India Hotel Golf Foxtrot Echo Delta Charlie Bravo Alpha"
        let capped = ParakeetLocalSTT.extractWindowTitleTerms(from: manyTitle)
        XCTAssertEqual(capped.count, 10)
        XCTAssertEqual(capped, capped.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })

        // Leftover "Skydive" removed from default vocabulary
        let vocab = ParakeetLocalSTT.extractVocabularyStrings(
            wakeWord: "benson",
            memorySnippet: nil,
            frontmostApp: "Cursor",
            maxTerms: 48,
            windowTitle: title
        )
        XCTAssertFalse(vocab.contains("Skydive"))
        XCTAssertTrue(vocab.contains("WakeAndSTTManager"))
        XCTAssertTrue(vocab.contains("Kenvero"))

    }

    func testDarianInt16LEToFloatPCMBufferAndListeningMeterHook() async throws {
        // 4 samples at 24 kHz mono Int16 LE: 0, 16384 (~0.5), -16384 (~-0.5), -32768 (-1.0)
        let samples: [Int16] = [0, 16_384, -16_384, Int16.min]
        let raw = samples.withUnsafeBytes { Data($0) }
        let buf = try XCTUnwrap(DarianTTSPlayer.makeFloatPCMBuffer(fromInt16LE: raw))
        XCTAssertEqual(buf.frameLength, 4)
        XCTAssertEqual(buf.format.sampleRate, 24_000, accuracy: 0.1)
        let ch = try XCTUnwrap(buf.floatChannelData?[0])
        XCTAssertEqual(ch[0], 0.0, accuracy: 1e-4)
        XCTAssertEqual(ch[1], 0.5, accuracy: 1e-4)
        XCTAssertEqual(ch[2], -0.5, accuracy: 1e-4)
        XCTAssertEqual(ch[3], -1.0, accuracy: 1e-4)

        // Single odd trailing byte yields nil cleanly
        XCTAssertNil(DarianTTSPlayer.makeFloatPCMBuffer(fromInt16LE: Data([0x01])))

        // Listening meter lock toggles cleanly and emits 0 when disabled
        let recordedLevel = OSAllocatedUnfairLock<Float?>(initialState: nil)
        await MainActor.run {
            WakeAndSTTManager.shared.onListeningVoiceLevel = { level in
                recordedLevel.withLock { $0 = level }
            }
            WakeAndSTTManager.shared.setListeningMeterActive(true)
            XCTAssertTrue(WakeAndSTTManager.isListeningMeterActiveForAudioTap)
            WakeAndSTTManager.shared.setListeningMeterActive(false)
            XCTAssertFalse(WakeAndSTTManager.isListeningMeterActiveForAudioTap)
            XCTAssertEqual(recordedLevel.withLock { $0 }, 0)
            WakeAndSTTManager.shared.onListeningVoiceLevel = nil
        }
    }

    func testWakeWordInsideOrAtEndOfCommandIsPreserved() {
        // Explicit wake + trailing self-reference ("Hi, this is Benson") must NOT wipe the command to empty
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(
                in: "Benson, open WhatsApp and message my Dad saying Hi, this is Benson.",
                wakeWord: "benson"
            ),
            "open WhatsApp and message my Dad saying Hi, this is Benson"
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(
                in: "Hey Benson, I'm Benson.",
                wakeWord: "benson"
            ),
            "I'm Benson"
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(
                in: "Benson, open WhatsApp, thanks Benson.",
                wakeWord: "benson"
            ),
            "open WhatsApp, thanks Benson"
        )
        // Punctuation before wake word still wakes normally
        XCTAssertEqual(
            WakeAndSTTManager.extractAfterWakeWord(
                in: "What is it? Benson, open YouTube",
                wakeWord: "benson"
            ),
            "open YouTube"
        )
        // Open-session non-address self-reference does NOT trigger direct-address wake trim
        XCTAssertNil(
            WakeAndSTTManager.extractAfterWakeWord(
                in: "open WhatsApp and message my Dad saying Hi, this is Benson.",
                wakeWord: "benson",
                requireDirectAddress: true
            )
        )
        XCTAssertEqual(
            WakeAndSTTManager.extractActiveCommand(
                fullText: "open WhatsApp and message my Dad saying Hi, this is Benson",
                wakeWord: "benson",
                capturedViaWakeWord: false,
                baseline: ""
            ),
            "open WhatsApp and message my Dad saying Hi, this is Benson"
        )
        // Parakeet / Cloud single-utterance cleanup keeps the full command even with a trailing or misheard leading wake word
        XCTAssertEqual(
            TranscriptHelpers.cleanRefinedTranscript(
                "Benson, open WhatsApp and message my Dad saying Hi, this is Benson.",
                wakeWord: "benson",
                capturedViaWakeWord: true
            ),
            "open WhatsApp and message my Dad saying Hi, this is Benson"
        )
        XCTAssertEqual(
            TranscriptHelpers.cleanRefinedTranscript(
                "Benson, open WhatsApp and message my friend Benson.",
                wakeWord: "benson",
                capturedViaWakeWord: true
            ),
            "open WhatsApp and message my friend Benson"
        )
        XCTAssertEqual(
            TranscriptHelpers.cleanRefinedTranscript(
                "Benson, open WhatsApp, thanks Benson.",
                wakeWord: "benson",
                capturedViaWakeWord: true
            ),
            "open WhatsApp, thanks Benson"
        )
        XCTAssertEqual(
            TranscriptHelpers.cleanRefinedTranscript(
                "Ansonsten, open WhatsApp and message my Dad saying Hi, this is Benson.",
                wakeWord: "benson",
                capturedViaWakeWord: true
            ),
            "Ansonsten, open WhatsApp and message my Dad saying Hi, this is Benson."
        )
        XCTAssertEqual(
            TranscriptHelpers.cleanRefinedTranscript(
                "open WhatsApp and message my Dad saying Hi, this is Benson.",
                wakeWord: "benson",
                capturedViaWakeWord: false
            ),
            "open WhatsApp and message my Dad saying Hi, this is Benson."
        )
        // Bare wake word and multi-word custom wake word still behave cleanly
        XCTAssertEqual(
            TranscriptHelpers.cleanRefinedTranscript("Hey Benson.", wakeWord: "benson", capturedViaWakeWord: true),
            ""
        )
        XCTAssertEqual(
            TranscriptHelpers.cleanRefinedTranscript("Hey Eleanor, open YouTube.", wakeWord: "Hey Eleanor", capturedViaWakeWord: true),
            "open YouTube"
        )
    }
}
