import FluidAudio
import Foundation
import XCTest
@testable import JarvisCore

/// The speech pipeline after the speech tests: the voice pack on every whole utterance, the wake word cut out of the
/// audio, no gain control or decode-time screen words, the reply's echo tail recorded, a less eager endpoint with
/// continuations joined, and the three transcription modes (on this Mac, hybrid, cloud).
final class SpeechUpgradeTests: XCTestCase {

    // MARK: - Words and the wake-word cut

    private func token(_ piece: String, _ start: Double, _ end: Double, _ conf: Float = 0.99) -> TokenTiming {
        TokenTiming(token: piece, tokenId: 0, startTime: start, endTime: end, confidence: conf)
    }

    func testTokensGroupIntoTheModelsWordsWithTheirLowestConfidence() {
        let tokens = [
            token("▁Ben", 0.40, 0.56, 0.98), token("son", 0.56, 0.72, 0.91), token(",", 0.72, 0.80, 0.97),
            token("▁switch", 0.96, 1.28), token("▁to", 1.28, 1.36), token("▁Sl", 1.44, 1.52, 0.62), token("ack", 1.52, 1.68)
        ]
        let words = LocalTranscription.words(from: tokens)
        XCTAssertEqual(words.map(\.text), ["Benson,", "switch", "to", "Slack"])
        XCTAssertEqual(words[0].start, 0.40, accuracy: 1e-9)
        XCTAssertEqual(words[0].end, 0.80, accuracy: 1e-9, "punctuation belongs to the word before it")
        XCTAssertEqual(words[0].confidence, 0.91, accuracy: 1e-6)
        XCTAssertEqual(words[3].confidence, 0.62, accuracy: 1e-6)
    }

    private func words(_ spec: [(String, Double, Double)]) -> [RecognizedWord] {
        spec.map { RecognizedWord(text: $0.0, start: $0.1, end: $0.2, confidence: 0.95) }
    }

    func testTheCutFallsExactlyWhereTheWakeWordEnds() {
        let heard = words([("Benson,", 0.40, 0.80), ("switched", 0.96, 1.28), ("to", 1.28, 1.36), ("Slack", 1.44, 1.68)])
        XCTAssertEqual(WakeWordAudioCut.wakeEndSeconds(words: heard, wakeWord: "benson") ?? -1, 0.80, accuracy: 1e-9)
        XCTAssertEqual(WakeWordAudioCut.cutSamples(words: heard, wakeWord: "benson", clipSamples: 40_000), 12_800)
    }

    func testTheCutHandlesGreetingsTheTwoWordPhraseAndTheVoicePacksSpellings() {
        let hey = words([("Hey", 0.2, 0.4), ("Benson,", 0.4, 0.8), ("open", 0.9, 1.1), ("Mail", 1.1, 1.4)])
        XCTAssertEqual(WakeWordAudioCut.wakeEndSeconds(words: hey, wakeWord: "benson") ?? -1, 0.8, accuracy: 1e-9)
        XCTAssertEqual(WakeWordAudioCut.wakeEndSeconds(words: hey, wakeWord: "hey benson") ?? -1, 0.8, accuracy: 1e-9)
        // Ultra writes "Benes" or "Baynes"; after a wake-word capture they are the wake word.
        let benes = words([("Benes,", 0.3, 0.7), ("turn", 0.8, 1.0), ("the", 1.0, 1.1), ("volume", 1.1, 1.5), ("up", 1.5, 1.7)])
        XCTAssertEqual(WakeWordAudioCut.wakeEndSeconds(words: benes, wakeWord: "benson") ?? -1, 0.7, accuracy: 1e-9)
        // Speech that was not captured through the wake word is cut only after the exact name at its start.
        XCTAssertNil(WakeWordAudioCut.wakeEndSeconds(words: benes, wakeWord: "benson", leadingOnly: true))
        let exact = words([("Benson,", 0.3, 0.7), ("turn", 0.8, 1.0), ("it", 1.0, 1.1), ("up", 1.1, 1.3)])
        XCTAssertEqual(WakeWordAudioCut.wakeEndSeconds(words: exact, wakeWord: "benson", leadingOnly: true) ?? -1, 0.7, accuracy: 1e-9)
    }

    func testNoCutWithoutAnAddressOrWithNothingAfterIt() {
        XCTAssertNil(WakeWordAudioCut.wakeEndSeconds(
            words: words([("Open", 0.2, 0.5), ("the", 0.5, 0.6), ("Benson", 0.6, 1.0), ("folder", 1.0, 1.4)]), wakeWord: "benson"))
        XCTAssertNil(WakeWordAudioCut.wakeEndSeconds(words: words([("Benson.", 0.2, 0.6)]), wakeWord: "benson"))
        // Speech that was not a wake-word capture is cut only after a name at its very start.
        XCTAssertNil(WakeWordAudioCut.wakeEndSeconds(
            words: words([("I", 0.1, 0.2), ("told", 0.2, 0.4), ("Benson", 0.4, 0.8), ("already", 0.8, 1.2)]),
            wakeWord: "benson", leadingOnly: true))
        // Side talk, then a direct address: the cut is after the name that addresses Benson.
        let chatter = words([("Yeah,", 0.1, 0.3), ("sure.", 0.3, 0.6), ("Benson,", 1.0, 1.4), ("open", 1.5, 1.7), ("Safari", 1.7, 2.1)])
        XCTAssertEqual(WakeWordAudioCut.wakeEndSeconds(words: chatter, wakeWord: "benson") ?? -1, 1.4, accuracy: 1e-9)
        // Too little left after the cut.
        let short = words([("Benson,", 0.2, 0.9), ("go", 0.95, 1.0)])
        XCTAssertNil(WakeWordAudioCut.cutSamples(words: short, wakeWord: "benson", clipSamples: 17_000))
    }

    // MARK: - Gain control and the voice pack choice

    func testRecognitionAudioHasNoGainControl() {
        let quiet: [Int16] = (0..<8_000).map { i in Int16(Double(400) * sin(Double(i) * 0.05)) }
        let floats = ParakeetLocalSTT.pcm16ToFloat(quiet, minSampleCount: 4_000, trailingSilenceSamples: 0)
        XCTAssertEqual(floats.count, quiet.count)
        for i in stride(from: 0, to: quiet.count, by: 97) {
            XCTAssertEqual(floats[i], Float(quiet[i]) / 32_768, accuracy: 1e-7)
        }
        // Long commands are no longer cut to their last 15 s.
        let long = [Int16](repeating: 100, count: 400_000)
        XCTAssertEqual(ParakeetLocalSTT.pcm16ToFloat(long).count, 401_600)
    }

    private func plan(_ languages: [String]) -> SpeechLanguagePlan {
        SpeechLanguagePlan.resolve(preferredLanguages: languages) {
            AppleSpeechCommandTranscriber.bestLocale(for: $0, supported: ["en-US", "ja-JP", "fr-FR"])
        }
    }

    func testEnglishFirstAlwaysGetsV2AndUltraOnlyStandsInWhileItDownloads() {
        for languages in [["en-ZA", "af-ZA"], ["en-US", "es-ES"], ["en-GB"], ["en-IN", "hi-IN", "fr-FR"]] {
            let p = plan(languages)
            XCTAssertEqual(p.parakeetChoice(hasV2Cached: false, hasUltraCached: true), .englishV2, "\(languages)")
            XCTAssertEqual(p.parakeetChoice(hasV2Cached: true, hasUltraCached: true), .englishV2, "\(languages)")
            XCTAssertEqual(p.stopgapChoice(hasV2Cached: false, hasUltraCached: true), .multilingualUltra, "\(languages)")
            XCTAssertNil(p.stopgapChoice(hasV2Cached: true, hasUltraCached: true), "\(languages)")
            XCTAssertNil(p.stopgapChoice(hasV2Cached: false, hasUltraCached: false), "\(languages)")
        }
        let french = plan(["fr-FR", "en-US"])
        XCTAssertEqual(french.parakeetChoice(hasV2Cached: true, hasUltraCached: false), .multilingualUltra)
        XCTAssertNil(french.stopgapChoice(hasV2Cached: true, hasUltraCached: false))
    }

    func testEarlybirdNeverStandsAsTheFinalCommand() {
        for text in ["scroll down", "open YouTube", "go to sleep", "close tab", "reply to Sarah saying thanks"] {
            XCTAssertTrue(EarlybirdLocalSTT.shouldRefineWithParakeet(
                update: nil, commandText: text, wakeWord: "benson", capturedViaWakeWord: true), text)
        }
    }

    // MARK: - Echo tail and pre-roll

    func testTheFloorAfterAReplyIsWhereItsEchoTailBegan() {
        XCTAssertEqual(WakeAndSTTManager.unmuteFloorCursor(now: 100_000, echoTailStart: nil), 100_000)
        // 360 ms tail recorded from 94_240: the floor is its start plus the 50 ms output-latency guard.
        XCTAssertEqual(WakeAndSTTManager.unmuteFloorCursor(now: 100_000, echoTailStart: 94_240), 95_040)
        XCTAssertEqual(WakeAndSTTManager.unmuteFloorCursor(now: 100_000, echoTailStart: 99_900), 100_000)
    }

    func testHeadphonesNeedNoEchoTail() {
        XCTAssertEqual(DarianTTSPlayer.postPlaybackMuteTailMs(didPlayAudio: true, usingBargeInAEC: false, vqeActive: false), 360)
        XCTAssertEqual(DarianTTSPlayer.postPlaybackMuteTailMs(didPlayAudio: true, usingBargeInAEC: false, vqeActive: false, headphones: true), 0)
    }

    // MARK: - Endpoint

    func testCommasAndCorrectionOpenersHoldTheEndpoint() {
        for text in ["cancel", "Reply to Mohammed and say thanks,", "actually", "no", "No,", "make it bigger, I mean",
                     "search for..."] {
            XCTAssertTrue(VoiceEndpointPolicy.endsOnMidThoughtPause(text), text)
        }
        for text in ["open YouTube", "click cancel button", "say no to the invite", "turn the volume up", "No thanks"] {
            XCTAssertFalse(VoiceEndpointPolicy.endsOnMidThoughtPause(text), text)
        }
        let context = VoiceEndpointPolicy.Context(usingEarlybird: true)
        XCTAssertGreaterThanOrEqual(VoiceEndpointPolicy.targetSilenceMs(for: "Reply to Mohammed and say thanks,", context: context), 700)
        XCTAssertGreaterThanOrEqual(VoiceEndpointPolicy.targetSilenceMs(for: "cancel", context: context), 700)
        XCTAssertEqual(VoiceEndpointPolicy.fallbackSilenceMs(for: "cancel"), VoiceLexicon.active.endpoint.fallbackTrailingMs)
        // Smart Turn cannot cut a comma short; a clearly finished command keeps its fast commit.
        XCTAssertFalse(SmartTurnController.judges(partial: "Reply to Mohammed and say thanks,"))
        XCTAssertTrue(SmartTurnController.judges(partial: "Reply to Mohammed and say thanks"))
        XCTAssertEqual(SmartTurnController.targetSilenceMs(baseMs: 460, probability: 0.98, partial: "Reply to Mohammed and say thanks"), 160)
        XCTAssertEqual(VoiceEndpointPolicy.targetSilenceMs(for: "open YouTube", context: context), VoiceLexicon.active.endpoint.earlybird.instantCommandMs)
    }

    func testSpeechRightAfterACommitHoldsUntilItIsJoined() {
        // Within the merge window any words hold (the tail rule and the three-word release do not apply).
        XCTAssertTrue(VoiceHoldPolicy.shouldStartHold(heard: "that works for me", onsetMsAfterCommit: 400, continuesCommand: true))
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "that works for me", onsetMsAfterCommit: 400))
        XCTAssertFalse(VoiceHoldPolicy.shouldStartHold(heard: "um", onsetMsAfterCommit: 400, continuesCommand: true), "fillers never hold")
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "that works for me", heldMs: 600, ended: false, continuesCommand: true), .hold)
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "that works for me", heldMs: 900, ended: true, continuesCommand: true), .redirect)
        XCTAssertEqual(VoiceHoldPolicy.decide(utterance: "", heldMs: 1_000, ended: false, continuesCommand: true), .release("no words"))
    }

    // MARK: - Transcription modes

    func testModeTextIsPlain() {
        XCTAssertEqual(TranscriptionMode.allCases.map(\.title), ["On this Mac", "Hybrid", "Cloud"])
        XCTAssertEqual(TranscriptionMode.local.detail, "Free and private.")
        XCTAssertEqual(TranscriptionMode.hybrid.detail, "Sends only unclear speech to the cloud.")
        XCTAssertEqual(TranscriptionMode.cloud.detail, "Most accurate. Sends all your speech.")
        for mode in TranscriptionMode.allCases {
            XCTAssertFalse((mode.title + mode.detail).contains("\u{2014}"), "no em dashes in UI text")
        }
        XCTAssertEqual(SettingsIndex.entry(withID: "voice.transcription")?.page, .voice)
        XCTAssertTrue(SettingsSearch.results(for: "cloud").contains(SettingsIndex.transcription))
        XCTAssertTrue(SettingsSearch.results(for: "groq").isEmpty, "the old Groq key stays out of Settings")
    }

    func testProviderOrderIsOpenRouterThenOpenAIThenGroq() {
        XCTAssertEqual(CloudTranscriptionPolicy.provider(hasOpenRouterKey: true, hasOpenAIKey: true, hasGroqKey: true), .openRouter)
        XCTAssertEqual(CloudTranscriptionPolicy.provider(hasOpenRouterKey: false, hasOpenAIKey: true, hasGroqKey: true), .openAI)
        XCTAssertEqual(CloudTranscriptionPolicy.provider(hasOpenRouterKey: false, hasOpenAIKey: false, hasGroqKey: true), .groq)
        XCTAssertNil(CloudTranscriptionPolicy.provider(hasOpenRouterKey: false, hasOpenAIKey: false, hasGroqKey: false))
        XCTAssertEqual(CloudTranscriptionProvider.openRouter.model, "elevenlabs/scribe-v3")
        XCTAssertEqual(CloudTranscriptionProvider.openRouter.endpoint.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
        XCTAssertEqual(CloudTranscriptionProvider.groq.estimatedCostUSD(seconds: 2), 10 * 0.111 / 3600, accuracy: 1e-12, "Groq bills at least 10 s")
    }

    func testWhenAudioMayLeaveTheMac() {
        func decide(_ mode: TranscriptionMode, provider: CloudTranscriptionProvider? = .openRouter, conf: Float? = 0.9,
                    text: Bool = true, samples: Int = 32_000, secure: Bool = false, overLimit: Bool = false) -> CloudTranscriptionPolicy.Decision {
            CloudTranscriptionPolicy.decide(mode: mode, provider: provider, localConfidence: conf, localHasText: text,
                                            audioSamples: samples, secureFieldFocused: secure, overDailyLimit: overLimit)
        }
        XCTAssertEqual(decide(.local, conf: 0.1), .keepLocal(.localMode))
        XCTAssertEqual(decide(.hybrid, conf: 0.69), .send(.openRouter, .hybridLowConfidence(0.69)))
        XCTAssertEqual(decide(.hybrid, conf: 0.70), .keepLocal(.confident))
        XCTAssertEqual(decide(.hybrid, conf: nil), .send(.openRouter, .hybridNoLocalResult))
        XCTAssertEqual(decide(.cloud, conf: 0.99), .send(.openRouter, .cloudMode))
        XCTAssertEqual(decide(.cloud, provider: nil), .keepLocal(.noKey))
        XCTAssertEqual(decide(.cloud, secure: true), .keepLocal(.secureField), "never while a password field is in use")
        XCTAssertEqual(decide(.hybrid, conf: 0.2, secure: true), .keepLocal(.secureField))
        XCTAssertEqual(decide(.cloud, overLimit: true), .keepLocal(.dailyLimit))
        XCTAssertEqual(decide(.cloud, samples: 1_000), .keepLocal(.tooShort))
    }

    // MARK: - Requests and replies

    func testOpenRouterRequestIsTheDocumentedJSON() throws {
        let wav = TranscriptHelpers.wrapPCM16kMonoInWAV([Int16](repeating: 7, count: 1_600))
        let request = CloudTranscriptionClient.makeRequest(
            wav: wav, provider: .openRouter, apiKey: "test-key", languageCode: "en",
            endpoint: CloudTranscriptionProvider.openRouter.endpoint
        )
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "elevenlabs/scribe-v3")
        XCTAssertEqual(body["language"] as? String, "en")
        XCTAssertNil(body["provider"], "no routing fields, as measured")
        let audio = try XCTUnwrap(body["input_audio"] as? [String: Any])
        XCTAssertEqual(audio["format"] as? String, "wav")
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(audio["data"] as? String)), wav)
    }

    func testOpenAIAndGroqUseTheMultipartUpload() throws {
        let wav = TranscriptHelpers.wrapPCM16kMonoInWAV([Int16](repeating: 7, count: 1_600))
        for provider in [CloudTranscriptionProvider.openAI, .groq] {
            let request = CloudTranscriptionClient.makeRequest(wav: wav, provider: provider, apiKey: "k", languageCode: "en-US",
                                                               endpoint: provider.endpoint)
            XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
            let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(body.contains("name=\"model\"\r\n\r\n\(provider.model)\r\n"), provider.label)
            XCTAssertTrue(body.contains("filename=\"command.wav\""), provider.label)
            XCTAssertFalse(body.contains("name=\"language\""), "a region tag is not a two-letter language code")
        }
    }

    func testRepliesParseTextAndReportedCost() {
        let reply = CloudTranscriptionClient.parseResponse(Data(#"{"text":" Switch to Slack. ","usage":{"seconds":2.1,"cost":0.000117}}"#.utf8))
        XCTAssertEqual(reply?.text, "Switch to Slack.")
        XCTAssertEqual(reply?.reportedCostUSD ?? 0, 0.000117, accuracy: 1e-12)
        XCTAssertEqual(CloudTranscriptionClient.parseResponse(Data(#"{"text":"Thank you."}"#.utf8))?.text, "")
        XCTAssertNil(CloudTranscriptionClient.parseResponse(Data(#"{"error":"bad"}"#.utf8)))
    }

    // MARK: - Mode behaviour end to end (stubbed network, no real key)

    @MainActor
    func testHybridSendsOnlyUnclearSpeechAndCloudSendsEverythingWithLocalFallback() async throws {
        let state = AppState.shared
        let savedMode = state.transcriptionMode
        let savedKey = state.hasOpenRouterKey
        let savedLimit = state.dailySpendLimitUSD
        let savedLoadKey = CommandTranscriber.loadKey
        let savedSecure = CommandTranscriber.isSecureFieldFocused
        let savedClient = CommandTranscriber.client
        defer {
            state.transcriptionMode = savedMode
            state.hasOpenRouterKey = savedKey
            state.dailySpendLimitUSD = savedLimit
            CommandTranscriber.loadKey = savedLoadKey
            CommandTranscriber.isSecureFieldFocused = savedSecure
            CommandTranscriber.client = savedClient
            StubTranscriptionProtocol.reset()
        }
        state.hasOpenRouterKey = true
        state.dailySpendLimitUSD = 10_000
        CommandTranscriber.loadKey = { _ in "stub-key" }
        CommandTranscriber.isSecureFieldFocused = { false }
        CommandTranscriber.client = CloudTranscriptionClient(session: StubTranscriptionProtocol.session())
        StubTranscriptionProtocol.reply = (200, #"{"text":"Switch to Slack and open the design channel.","usage":{"cost":0.0002}}"#, 0)

        let audio = [Int16](repeating: 0, count: 32_000)
        func pass(_ conf: Float?) -> LocalCommandPass {
            LocalCommandPass(status: .text, text: "switch to slack and open the design tunnel", minConfidence: conf, latencyMs: 45,
                             engine: "Parakeet v2", audio: audio, wakeCutSamples: nil, windowSamples: audio.count)
        }
        func run(_ local: LocalCommandPass) async -> FinalCommandTranscript {
            await CommandTranscriber.finalize(local: local, fallbackText: "", fallbackLabel: "Earlybird", fallbackConfidence: nil,
                                              wakeWord: "benson", viaWakeWord: false, languageCode: "en")
        }

        state.transcriptionMode = .local
        var result = await run(pass(0.2))
        XCTAssertFalse(result.usedCloud)
        XCTAssertEqual(StubTranscriptionProtocol.requests, 0, "on this Mac nothing is sent")

        state.transcriptionMode = .hybrid
        result = await run(pass(0.95))
        XCTAssertFalse(result.usedCloud)
        XCTAssertEqual(StubTranscriptionProtocol.requests, 0, "a confident local pass stays local")
        result = await run(pass(0.4))
        XCTAssertTrue(result.usedCloud)
        XCTAssertEqual(result.text, "Switch to Slack and open the design channel.")
        XCTAssertEqual(StubTranscriptionProtocol.requests, 1)

        state.transcriptionMode = .cloud
        result = await run(pass(0.99))
        XCTAssertTrue(result.usedCloud)
        XCTAssertEqual(StubTranscriptionProtocol.requests, 2)
        // A password field: nothing is sent.
        CommandTranscriber.isSecureFieldFocused = { true }
        result = await run(pass(0.99))
        XCTAssertFalse(result.usedCloud)
        XCTAssertEqual(StubTranscriptionProtocol.requests, 2)
        CommandTranscriber.isSecureFieldFocused = { false }
        // Errors and timeouts fall back to this Mac's text.
        StubTranscriptionProtocol.reply = (500, #"{"error":"x"}"#, 0)
        result = await run(pass(0.99))
        XCTAssertFalse(result.usedCloud)
        XCTAssertEqual(result.text, "switch to slack and open the design tunnel")
        StubTranscriptionProtocol.reply = (200, #"{"text":"late"}"#, 3.2)
        let began = Date()
        result = await run(pass(0.99))
        XCTAssertFalse(result.usedCloud)
        XCTAssertLessThan(Date().timeIntervalSince(began), 3.0, "waits at most the timeout")
        XCTAssertEqual(result.text, "switch to slack and open the design tunnel")
        // Today's spending limit reached: stays local.
        StubTranscriptionProtocol.reply = (200, #"{"text":"Switch to Slack."}"#, 0)
        state.dailySpendLimitUSD = 0.0000001
        let before = StubTranscriptionProtocol.requests
        state.recordUsage(inputTokens: 0, cachedReadTokens: 0, outputTokens: 0, estimatedUSD: 0.000001)
        result = await run(pass(0.99))
        XCTAssertFalse(result.usedCloud)
        XCTAssertEqual(StubTranscriptionProtocol.requests, before)
    }

    @MainActor
    func testTheCloudCallsCostIsCountedAndLogged() async throws {
        let state = AppState.shared
        let saved = (state.transcriptionMode, state.hasOpenRouterKey, state.dailySpendLimitUSD)
        let savedLoadKey = CommandTranscriber.loadKey
        let savedSecure = CommandTranscriber.isSecureFieldFocused
        let savedClient = CommandTranscriber.client
        defer {
            state.transcriptionMode = saved.0
            state.hasOpenRouterKey = saved.1
            state.dailySpendLimitUSD = saved.2
            CommandTranscriber.loadKey = savedLoadKey
            CommandTranscriber.isSecureFieldFocused = savedSecure
            CommandTranscriber.client = savedClient
            StubTranscriptionProtocol.reset()
        }
        state.transcriptionMode = .cloud
        state.hasOpenRouterKey = true
        state.dailySpendLimitUSD = 10_000
        CommandTranscriber.loadKey = { _ in "stub-key" }
        CommandTranscriber.isSecureFieldFocused = { false }
        CommandTranscriber.client = CloudTranscriptionClient(session: StubTranscriptionProtocol.session())
        StubTranscriptionProtocol.reply = (200, #"{"text":"Open Figma.","usage":{"cost":0.25}}"#, 0)
        let spentBefore = state.usageStats.totalEstimatedUSD
        let audio = [Int16](repeating: 0, count: 32_000)
        let local = LocalCommandPass(status: .text, text: "open figment", minConfidence: 0.99, latencyMs: 40,
                                     engine: "Parakeet v2", audio: audio, wakeCutSamples: nil, windowSamples: audio.count)
        let result = await CommandTranscriber.finalize(local: local, fallbackText: "", fallbackLabel: "Earlybird", fallbackConfidence: nil,
                                                       wakeWord: "benson", viaWakeWord: false, languageCode: "en")
        XCTAssertEqual(result.text, "Open Figma.")
        XCTAssertEqual(state.usageStats.totalEstimatedUSD - spentBefore, 0.25, accuracy: 1e-9)
        let line = try XCTUnwrap(state.recentLog.last(where: { $0.contains("Cloud transcription:") }))
        XCTAssertTrue(line.contains("OpenRouter elevenlabs/scribe-v3"), line)
        XCTAssertTrue(line.contains("$0.2500"), line)
        XCTAssertTrue(line.contains("cloud mode"), line)
        XCTAssertTrue(line.contains(" ms,"), line)
    }

    func testTheTimeoutRaceReturnsWhicheverComesFirst() async {
        let fast = Task<Int?, Never> { 7 }
        let fastValue = await CommandTranscriber.value(of: fast, timeoutSeconds: 1)
        XCTAssertEqual(fastValue, 7)
        let slow = Task<Int?, Never> {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return 9
        }
        let began = Date()
        let slowValue = await CommandTranscriber.value(of: slow, timeoutSeconds: 0.2)
        XCTAssertNil(slowValue)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.0)
    }

    /// Against the local mock of OpenRouter's API (scripts/stt_eval/mock_openrouter.py): no key, no spending.
    ///
    ///     python3 scripts/stt_eval/mock_openrouter.py --port 8765 &
    ///     BENSON_MOCK_OPENROUTER_URL=http://127.0.0.1:8765/api/v1/audio/transcriptions swift test --filter SpeechUpgradeTests
    func testOpenRouterRequestAgainstTheLocalMockServer() async throws {
        guard let raw = ProcessInfo.processInfo.environment["BENSON_MOCK_OPENROUTER_URL"], let url = URL(string: raw),
              url.host == "127.0.0.1" || url.host == "localhost" else {
            throw XCTSkip("Start scripts/stt_eval/mock_openrouter.py and set BENSON_MOCK_OPENROUTER_URL")
        }
        let pcm: [Int16] = (0..<24_000).map { i in Int16(2_000 * sin(Double(i) * 0.03)) }
        let result = await CloudTranscriptionClient().transcribe(
            pcm16k: pcm, provider: .openRouter, apiKey: "mock-key", languageCode: "en", endpoint: url
        )
        switch result {
        case .success(let response):
            XCTAssertEqual(response.text, "unknown audio", "the mock answers unknown clips with this text")
            XCTAssertEqual(response.reportedCostUSD ?? 0, 1.5 * 0.0000555555555556, accuracy: 1e-9)
        case .failure(let failure):
            XCTFail("mock request failed: \(failure)")
        }
        let unauthorized = await CloudTranscriptionClient().transcribe(
            pcm16k: pcm, provider: .openRouter, apiKey: "", languageCode: "en", endpoint: url
        )
        if case .failure(.http(let code)) = unauthorized {
            XCTAssertEqual(code, 401)
        } else {
            XCTFail("an empty key must be refused")
        }
    }
}

/// Answers transcription requests in-process, counting them; `reply` is (status, body, delay in seconds).
final class StubTranscriptionProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var reply: (Int, String, Double) = (200, #"{"text":""}"#, 0)
    nonisolated(unsafe) static var requests = 0
    private static let lock = NSLock()

    static func reset() {
        lock.withLock {
            reply = (200, #"{"text":""}"#, 0)
            requests = 0
        }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTranscriptionProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body, delay) = Self.lock.withLock { () -> (Int, String, Double) in
            Self.requests += 1
            return Self.reply
        }
        let url = request.url!
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(body.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
