@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os
import XCTest
@testable import JarvisCore

/// The open mic while something plays (`OpenMicMediaPolicy`, `MediaPlaybackMonitor`), and the live words in the bar
/// (`LivePreviewText`, `LivePreviewPolicy`).
final class OpenMicMediaTests: XCTestCase {

    private func verdict(_ speechStart: Double, _ now: Double, _ playback: [PlaybackInterval]) -> OpenMicMediaPolicy.Verdict {
        OpenMicMediaPolicy.verdict(speechStart: speechStart, now: now, playback: playback)
    }

    // MARK: - Whose speech is it

    func testSpeechWhileSomethingPlaysNeedsTheWakeWord() {
        XCTAssertEqual(verdict(100, 101, []), .open)
        XCTAssertEqual(verdict(100, 101, [PlaybackInterval(start: 0)]), .held, "on before Benson looked")
        XCTAssertEqual(verdict(100, 101, [PlaybackInterval(start: 90)]), .held)
        XCTAssertEqual(verdict(100, 101, [PlaybackInterval(start: 40, end: 90)]), .open, "over long before")
        XCTAssertEqual(verdict(100, 110, [PlaybackInterval(start: 90, end: 108)]), .held, "it ended, but its words are in there")
        XCTAssertEqual(verdict(100, 101, [PlaybackInterval(start: 90, end: 99.9)]), .held, "its last word")
        XCTAssertEqual(verdict(100, 101, [PlaybackInterval(start: 90, end: 99.5)]), .open)
    }

    func testPlaybackThatStartsWhileTheUserTalks() {
        // Noticed a moment after its own first word.
        XCTAssertEqual(verdict(100, 100.6, [PlaybackInterval(start: 100.4)]), .held)
        // "Play the trailer", and the trailer starts on the last word.
        XCTAssertEqual(verdict(100, 102.5, [PlaybackInterval(start: 102)]), .open)
        // It goes on: the video is talking now.
        XCTAssertEqual(verdict(100, 103, [PlaybackInterval(start: 102)]), .held)
    }

    func testAnAlertSoundHoldsNothingBack() {
        XCTAssertEqual(verdict(100, 102, [PlaybackInterval(start: 100.1, end: 101)]), .open)
        XCTAssertEqual(verdict(100, 102, [PlaybackInterval(start: 99.8, end: 101.6)]), .held, "longer than an alert")
    }

    func testAfterBensonPressedPauseASilentStreamDoesNotCount() {
        let playing = [PlaybackInterval(start: 50)]
        func effective(_ speechStart: Double, onsets: [Double] = []) -> OpenMicMediaPolicy.Verdict {
            verdict(speechStart, speechStart + 1, OpenMicMediaPolicy.afterOwnPause(playing, pausedAt: 100, onsets: onsets, speechStart: speechStart))
        }
        XCTAssertEqual(effective(103, onsets: [103]), .open, "quiet since the pause")
        XCTAssertEqual(effective(100.8, onsets: [100.8]), .held, "too soon to tell")
        XCTAssertEqual(effective(103, onsets: [101.5, 103]), .held, "it went on talking")
        XCTAssertEqual(effective(103, onsets: [100.2, 103]), .open, "the end of the word pause")
        XCTAssertEqual(verdict(103, 104, OpenMicMediaPolicy.afterOwnPause(playing, pausedAt: nil, onsets: [], speechStart: 103)), .held)
        let later = OpenMicMediaPolicy.afterOwnPause([PlaybackInterval(start: 102)], pausedAt: 100, onsets: [], speechStart: 103)
        XCTAssertEqual(verdict(103, 104, later), .held, "something new started after the pause")
    }

    // MARK: - Local commands

    func testOnlyAWholeLocalCommandPasses() {
        for (said, command) in [
            ("Pause.", "pause"), ("Mute", "mute"), ("Volume up.", "volume up"), ("Full screen", "full screen"),
            ("full-screen", "full screen"), ("Pause the video, please.", "pause the video"), ("Please unmute", "unmute"),
            ("can you turn it down", "turn it down"), ("Skip ten seconds.", "skip 10 seconds"), ("Stop.", "pause"),
            ("Stop the music", "pause"), ("Scroll down", "scroll down")
        ] {
            XCTAssertEqual(OpenMicMediaPolicy.localCommand(in: said), command, said)
        }
        for said in [
            "", "so pause", "pause and think about it", "the volume up here", "stop doing that", "play it by ear",
            "click the second one", "open YouTube", "what is this",
            // A video can say these too, and they would act on the user's work.
            "enter", "close tab", "paste", "save", "undo", "new tab", "send"
        ] {
            XCTAssertNil(OpenMicMediaPolicy.localCommand(in: said), said)
        }
    }

    func testLocalCommandsAreShortEnoughToBeHeard() {
        for command in OpenMicMediaPolicy.localCommands {
            XCTAssertLessThanOrEqual(command.split(separator: " ").count, OpenMicMediaPolicy.maxLocalCommandWords, command)
            XCTAssertEqual(OpenMicMediaPolicy.localCommand(in: command), command)
        }
    }

    func testAVideoApprovesNothing() {
        XCTAssertFalse(WakeAndSTTManager.approvesWhileMediaPlays("so just go ahead and click it", wakeWord: "benson"))
        XCTAssertFalse(WakeAndSTTManager.approvesWhileMediaPlays("Go ahead.", wakeWord: "benson"))
        XCTAssertFalse(WakeAndSTTManager.approvesWhileMediaPlays("they had to confirm it twice", wakeWord: "benson"))
        XCTAssertTrue(WakeAndSTTManager.approvesWhileMediaPlays("Confirm.", wakeWord: "benson"))
        XCTAssertTrue(WakeAndSTTManager.approvesWhileMediaPlays("Benson, go ahead", wakeWord: "benson"))
    }

    func testTheWakeWordOverAVideoIsAsStrictAsAsleep() {
        func address(_ text: String) -> (startSeconds: Double, command: String)? {
            WakeWordAudioCut.directAddress(words: words(text), wakeWord: "benson")
        }
        let over = address("and that is the whole trick. Benson, pause the video")
        XCTAssertEqual(over?.command, "pause the video")
        XCTAssertEqual(over?.startSeconds ?? 0, 1.8, accuracy: 0.001)
        XCTAssertEqual(address("Benson, actually make that forty dollars")?.command, "actually make that forty dollars")
        XCTAssertEqual(address("But that was like a mess Benson, email Siobhan the slides")?.command, "email Siobhan the slides")
        XCTAssertNil(address("I met my friend Benson, who lives in Leeds"))
        XCTAssertNil(address("the new Benson Boone video is out"))
        XCTAssertNil(address("and that was it. Benson."), "the name alone")
        XCTAssertNil(address("so now we install the package"))
        XCTAssertNil(WakeAndSTTManager.openMicAddress(in: "play my discover Benson weekly", wakeWord: "benson", isHeldForMedia: true))
        XCTAssertEqual(WakeAndSTTManager.openMicAddress(in: "Benson pause", wakeWord: "benson", isHeldForMedia: true), "pause")
        XCTAssertNotNil(WakeAndSTTManager.openMicAddress(in: "see you Benson open mail", wakeWord: "benson", isHeldForMedia: false))
    }

    @MainActor
    func testThePassWithTheNameStandsWhenTheOneWithoutItLosesTheWords() {
        XCTAssertTrue(CommandTranscriber.losesWords("", comparedWith: "send a message to Priya"))
        XCTAssertTrue(CommandTranscriber.losesWords("Yeah.", comparedWith: "turn the volume up to 80%"))
        XCTAssertFalse(CommandTranscriber.losesWords("switch to Slack", comparedWith: "switched to Slack"))
        XCTAssertFalse(CommandTranscriber.losesWords("Go to YouTube", comparedWith: "go to you tube"))
        XCTAssertFalse(CommandTranscriber.losesWords("", comparedWith: ""))
    }

    /// Hiding a reply that is not being spoken must not touch the microphone: the audio before it holds the wake word.
    @MainActor
    func testHidingAReplyKeepsWhatTheMicrophoneHeard() async {
        XCTAssertFalse(WakeAndSTTManager.shared.isOutputSpeechMuted)
        let before = WakeAndSTTManager.shared.earliestUsableAudioCursor
        AppState.shared.dismissReply()
        XCTAssertEqual(WakeAndSTTManager.shared.earliestUsableAudioCursor, before)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        WakeAndSTTManager.shared.makeFileAudioSink()(buffer)
        AppState.shared.dismissReply()
        XCTAssertEqual(WakeAndSTTManager.shared.earliestUsableAudioCursor, before, "0.1 s later the floor has not moved")
        WakeAndSTTManager.shared.setOutputSpeechMuted(true)
        XCTAssertTrue(WakeAndSTTManager.shared.isOutputSpeechMuted)
        WakeAndSTTManager.shared.setOutputSpeechMuted(false)
        XCTAssertGreaterThan(WakeAndSTTManager.shared.earliestUsableAudioCursor, before, "after a real reply it does")
    }

    // MARK: - What plays, and whether the microphone hears it

    func testHeadphonesAndSilenceAreNotHeardInTheRoom() {
        typealias Device = AudioOutputProbe.Device
        let builtIn = kAudioDeviceTransportTypeBuiltIn
        let bluetooth = kAudioDeviceTransportTypeBluetooth
        func heard(_ device: Device) -> Bool { AudioOutputProbe.isHeardInTheRoom(device) }
        XCTAssertTrue(heard(Device(name: "MacBook Pro Speakers", transport: builtIn, volume: 0.19)))
        XCTAssertFalse(heard(Device(name: "MacBook Pro Speakers", transport: builtIn, volume: 0.02)))
        XCTAssertFalse(heard(Device(name: "MacBook Pro Speakers", transport: builtIn, volume: 0.5, muted: true)))
        XCTAssertFalse(heard(Device(name: "External Headphones", transport: builtIn, isHeadphoneJack: true, volume: 0.5)))
        XCTAssertFalse(heard(Device(name: "AirPods Pro", transport: bluetooth, volume: 0.5)))
        XCTAssertFalse(heard(Device(name: "WH-1000XM5", transport: bluetooth, volume: 0.5)), "Bluetooth is headphones unless it says otherwise")
        XCTAssertTrue(heard(Device(name: "JBL Flip 6", transport: bluetooth, volume: 0.5)))
        XCTAssertTrue(heard(Device(name: "Kitchen Speaker", transport: bluetooth)))
        XCTAssertFalse(heard(Device(name: "USB Headset", transport: kAudioDeviceTransportTypeUSB)))
        XCTAssertTrue(heard(Device(name: "LG UltraFine", transport: kAudioDeviceTransportTypeDisplayPort)), "a display has no volume to read")
        XCTAssertFalse(heard(Device(name: "BlackHole 2ch", transport: kAudioDeviceTransportTypeVirtual)))
    }

    func testBensonAndAlertSoundsDoNotCount() {
        func ignored(_ id: String, pid: Int32 = 7) -> Bool { AudioOutputProbe.isIgnored(bundleID: id, pid: pid, ownPID: 1) }
        XCTAssertTrue(ignored("", pid: 1))
        XCTAssertTrue(ignored("com.kenveroworks.benson"))
        XCTAssertTrue(ignored("systemsoundserverd"))
        XCTAssertTrue(ignored("com.apple.speech.speechsynthesisd"))
        for app in ["com.brave.Browser.helper", "com.apple.avconferenced", "us.zoom.xos", "com.spotify.client", ""] {
            XCTAssertFalse(ignored(app), app)
        }
    }

    /// Reads this Mac's own Core Audio objects (nothing is played, no permission is needed).
    func testLookingAtTheRealMacIsQuick() {
        _ = AudioOutputProbe.shared.sample()
        let began = ContinuousClock.now
        for _ in 0..<20 { _ = AudioOutputProbe.shared.sample() }
        let ms = Double(CommandTranscriber.milliseconds(since: began)) / 20
        print("one look: \(ms) ms, now: \(AudioOutputProbe.shared.sample())")
        XCTAssertLessThan(ms, 40, "five looks a second must cost next to nothing")
    }

    func testPlaybackHistory() {
        var history = PlaybackHistory()
        XCTAssertTrue(history.record(playing: true, app: "a", now: 10))
        XCTAssertEqual(history.intervals, [PlaybackInterval(start: 0, app: "a")], "it may have been on for hours")
        XCTAssertFalse(history.record(playing: true, app: "a", now: 10.2))
        XCTAssertTrue(history.record(playing: false, app: nil, now: 12))
        XCTAssertTrue(history.record(playing: true, app: "a", now: 12.6))
        XCTAssertEqual(history.intervals.count, 1, "a short gap is the same playback")
        XCTAssertTrue(history.record(playing: false, app: nil, now: 20))
        XCTAssertFalse(history.record(playing: false, app: nil, now: 29.8))
        XCTAssertTrue(history.record(playing: true, app: "b", now: 30))
        XCTAssertEqual(history.intervals.last, PlaybackInterval(start: 29.8, app: "b"), "it began after the last look")
        XCTAssertTrue(history.record(playing: false, app: nil, now: 100))
        XCTAssertEqual(history.intervals.count, 1, "only the last minute is kept")
    }

    func testTheMonitorReportsChangesAndForgetsWhenItStops() {
        let playing = OSAllocatedUnfairLock(initialState: true)
        let monitor = MediaPlaybackMonitor(look: { .init(playing: playing.withLock { $0 }, app: "x") })
        let started = expectation(description: "started")
        let stopped = expectation(description: "stopped")
        monitor.onChange { $0 ? started.fulfill() : stopped.fulfill() }
        XCTAssertFalse(monitor.isPlaying)
        monitor.setActive(true)
        wait(for: [started], timeout: 3)
        XCTAssertTrue(monitor.isPlaying)
        monitor.setActive(false)
        wait(for: [stopped], timeout: 3)
        XCTAssertTrue(monitor.playback().isEmpty)
    }

    func testASilentTapIsOnlyTrustedOnceItHasCarriedSound() {
        let loopback = SystemAudioLoopback()
        XCTAssertFalse(loopback.hasCarriedSound)
        loopback._testWriteSamples([Float](repeating: 0, count: 480))
        XCTAssertFalse(loopback.hasCarriedSound, "no permission sounds the same as silence")
        loopback._testWriteSamples([Float](repeating: 0.1, count: 480))
        loopback._testWriteSamples([Float](repeating: 0, count: 480))
        XCTAssertTrue(loopback.hasCarriedSound)
    }

    // MARK: - The words in the bar

    private func words(_ text: String, step: Double = 0.3, confidence: Float = 0.95) -> [RecognizedWord] {
        text.split(separator: " ").enumerated().map { i, w in
            RecognizedWord(text: String(w), start: Double(i) * step, end: Double(i + 1) * step, confidence: confidence)
        }
    }

    func testWordsTwoPassesAgreeOnAreShownPlainly() {
        var preview = LivePreviewText()
        XCTAssertEqual(preview.add(words("Go to"), windowSeconds: 1), .init(confirmed: "", uncertain: "Go to"))
        XCTAssertEqual(preview.add(words("Go to YouTube."), windowSeconds: 1.3), .init(confirmed: "Go to", uncertain: "YouTube"))
        // A changed word is unconfirmed again, with everything after it.
        XCTAssertEqual(preview.add(words("Go to you too and"), windowSeconds: 2), .init(confirmed: "Go to", uncertain: "you too and"))
        XCTAssertEqual(preview.add(words("go to YouTube, and search"), windowSeconds: 2), .init(confirmed: "go to", uncertain: "YouTube, and search"))
    }

    func testAWordStillBeingSaidOrDoubtedIsNotShown() {
        var preview = LivePreviewText()
        XCTAssertEqual(preview.add(words("Open Sport"), windowSeconds: 0.62), .init(confirmed: "", uncertain: "Open"), "Spotify, half said")
        var doubted = words("Open Spotify and play")
        doubted[1] = RecognizedWord(text: "Spotty", start: 0.3, end: 0.6, confidence: 0.3)
        XCTAssertEqual(preview.add(doubted, windowSeconds: 2), .init(confirmed: "Open", uncertain: ""))
        XCTAssertEqual(preview.add([], windowSeconds: 2), .empty)
    }

    func testTheFinalPassIsShownWholeAndTheNextOneBuildsOnIt() {
        var preview = LivePreviewText()
        _ = preview.add(words("Search for"), windowSeconds: 1)
        XCTAssertEqual(preview.settle("Search for running shoes."), .init(confirmed: "Search for running shoes", uncertain: ""))
        XCTAssertEqual(preview.add(words("Search for running shoes under fifty"), windowSeconds: 3),
                       .init(confirmed: "Search for running shoes", uncertain: "under fifty"))
    }

    func testOnlyTheNewestWordsFitAndALongCommandIsHeardFromASettledWord() {
        var preview = LivePreviewText()
        let long = words((1...40).map { "w\($0)" }.joined(separator: " "))
        XCTAssertNil({ _ = preview.add(long, windowSeconds: 12.2); return preview.advance(windowSeconds: 12.2) }(), "nothing agreed yet")
        let shown = preview.add(long, windowSeconds: 12.2)
        XCTAssertEqual(shown, .init(confirmed: "w34 w35 w36 w37 w38 w39 w40", uncertain: ""))
        let cut = preview.advance(windowSeconds: 12.2)
        XCTAssertEqual(cut ?? 0, 8.1, accuracy: 0.001, "the last agreed word four seconds from the end")
        // The next pass starts there; the settled words still count.
        let rest = long[27...].map { RecognizedWord(text: $0.text, start: $0.start - 8.1, end: $0.end - 8.1, confidence: 0.95) }
        XCTAssertEqual(preview.add(Array(rest), windowSeconds: 4.1).confirmed, "w34 w35 w36 w37 w38 w39 w40")
        XCTAssertNil(preview.advance(windowSeconds: 4.1))
    }

    func testAPreviewPassIsNeverInTheWayOfTheFinalOne() {
        func start(_ since: Int = 1_000, shows: Bool = true, silence: Int = 20, speech: Int = 900, constrained: Bool = false) -> Bool {
            LivePreviewPolicy.shouldStart(msSinceLastStart: since, showsWords: shows, silenceMs: silence, speechMs: speech, isConstrained: constrained)
        }
        XCTAssertTrue(start())
        XCTAssertFalse(start(200), "one every 350 ms")
        XCTAssertTrue(start(200, shows: false), "closer together until something shows")
        XCTAssertFalse(start(silence: 100), "the speaker stopped: the final pass is next")
        XCTAssertFalse(start(speech: 200))
        XCTAssertFalse(start(constrained: true), "Low Power Mode shows no live words")
        // A pass takes about 50 ms: one started at the last moment is done before the final pass starts.
        XCTAssertLessThanOrEqual(LivePreviewPolicy.maxSilenceMs + 60, WakeAndSTTManager.finalPassStartSilenceMs)
    }
}
