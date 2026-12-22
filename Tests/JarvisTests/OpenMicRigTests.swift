@preconcurrency import AVFoundation
import Combine
import CoreAudio
import Foundation
import os
import XCTest
@testable import JarvisCore

/// The real voice loop (`WakeAndSTTManager`, Earlybird, Smart Turn, the voice pack), fed recorded audio at the pace of
/// the clock instead of a microphone, with a log of everything that leaves it: commands, early drafts, screenshot
/// warm-ups, page pre-opens, cloud transcription requests, and the live words in the bar. Nothing is played, no
/// microphone is opened, no bar appears and no request leaves the Mac (the cloud client gets a stub that refuses).
///
/// Speech groups (the speech tests, "The open mic while something plays"):
/// - video:      speech from the speakers only, the mic open after a command
/// - late:       the owner's command, and a video that starts talking right after it
/// - reopen:     nothing plays, then a long video starts talking into the open mic: playback is noticed up to a second
///               late, or someone's "okay" had already opened a capture
/// - followup:   the owner's follow-ups, nothing playing
/// - headphones: the same, while something plays into headphones
/// - held:       the same without the wake word, while something plays through the speakers
/// - wakemusic:  "Benson, ..." over quiet music
/// - wakevideo:  "Benson, ..." over a talking video
/// - local:      one-breath local commands ("pause", "volume up") over quiet music
/// - wake:       "Benson, ..." while dormant, nothing playing (live words and timing)
/// - scroll:     "scroll down" said once, several times, and with another command after it: when the page starts to
///               move, and how often it moves in all
///
///     BENSON_EVAL_DIR=TestData/stt-eval BENSON_RIG_OUT=<file.jsonl> BENSON_RIG_GROUPS=video,late,...
///     BENSON_RIG_LIMIT=<per group>
///
/// Run with CFFIXED_USER_HOME pointing at a scratch folder whose FluidAudio models link to TestData/models
/// (`scripts/stt_eval/run_eval.sh openmic`), outside any sandbox (the Neural Engine and `say` are system services).
@MainActor
final class OpenMicRigTests: XCTestCase {

    private var env: [String: String] { ProcessInfo.processInfo.environment }

    struct Heard: Encodable {
        var at: Double
        var text: String
        var openMic: Bool
    }
    struct Caption: Encodable {
        var at: Double
        var confirmed: String
        var uncertain: String
    }
    struct TrialRecord: Encodable {
        var group: String
        var clip: String
        var ref: String
        var speechStart: Double
        var speechEnd: Double
        var commands: [Heard] = []
        var steering: [Heard] = []
        var drafts: [Heard] = []
        var warmups: [Heard] = []
        var preopens = 0
        var cloudCalls = 0
        var captions: [Caption] = []
        /// Scrolls that ran while the words were still coming in, and what the small engine heard.
        var scrolls: [Heard] = []
        var live: [Heard] = []
        /// How often the page should move in all, for the scroll group.
        var expectedScrolls: Int?
        var cpuMs = 0
        var seconds = 0.0
        var log: [String] = []
    }

    struct Trial {
        var group: String
        var clip: String
        var ref: String
        var audio: [Float]
        var rate: Double
        var awake: Bool
        var speechStart: Double
        var speechEnd: Double
        /// When something starts playing, in seconds of this trial (nil: never; 0: before it).
        var mediaFrom: Double?
        var headphones = false
        var cloud = false
        var expectedScrolls: Int?
    }

    // MARK: - Building the audio

    private static let lead = 0.9
    private static let trail = 2.6

    private func trial(group: String, clip: String, ref: String, near: [Float], rate: Double, awake: Bool,
                       far: [Float] = [], farAt: Double = 0, farGain: Float = 0.35, mediaFrom: Double?,
                       headphones: Bool = false, cloud: Bool = false) -> Trial {
        let lead = Int(Self.lead * rate)
        let nearBounds = near.isEmpty ? (0, 0) : AppCapture.speechBounds(near, rate: rate)
        let farStart = Int(farAt * rate)
        let total = max(lead + near.count, farStart + far.count) + Int(Self.trail * rate)
        var mic = AppCapture.roomTone(count: total, rate: rate, seed: 3)
        for i in 0..<near.count { mic[lead + i] += near[i] }
        // The speakers as the microphone hears them: quieter, with one reflection.
        let echo = Int(0.045 * rate)
        for i in 0..<far.count {
            if farStart + i < total { mic[farStart + i] += far[i] * farGain }
            if farStart + i + echo < total { mic[farStart + i + echo] += far[i] * farGain * 0.4 }
        }
        let bounds = near.isEmpty
            ? { () -> (Double, Double) in
                let b = AppCapture.speechBounds(far, rate: rate)
                return (farAt + Double(b.0) / rate, farAt + Double(b.1) / rate)
            }()
            : (Self.lead + Double(nearBounds.0) / rate, Self.lead + Double(nearBounds.1) / rate)
        return Trial(group: group, clip: clip, ref: ref, audio: mic, rate: rate, awake: awake,
                     speechStart: bounds.0, speechEnd: bounds.1, mediaFrom: mediaFrom, headphones: headphones, cloud: cloud)
    }

    /// A quiet pad of three slow chords: sound with no words in it.
    private static func music(seconds: Double, rate: Double, level: Float = 0.02) -> [Float] {
        let chords: [[Double]] = [[220, 277.2, 329.6], [196, 246.9, 293.7], [174.6, 220, 261.6]]
        return (0..<Int(seconds * rate)).map { i in
            let t = Double(i) / rate
            let chord = chords[Int(t / 2) % chords.count]
            let swell = 0.7 + 0.3 * sin(2 * .pi * 0.5 * t)
            return Float(chord.map { sin(2 * .pi * $0 * t) }.reduce(0, +) / 3 * swell) * level
        }
    }

    private static let localPhrases = [
        "pause", "play", "mute", "unmute", "volume up", "volume down", "full screen", "exit full screen",
        "next track", "pause the video", "skip forward", "captions on", "stop", "scroll down"
    ]

    /// What is said, with "|" for a short pause, how often the page should move, and what else is left to do.
    private static let scrollPhrases: [(said: String, moves: Int)] = [
        ("scroll down", 1), ("scroll up", 1), ("page down", 1), ("scroll down please", 1),
        ("scroll down|scroll down", 2), ("scroll down|scroll down|scroll down", 3), ("scroll up|scroll up|scroll up", 3),
        ("scroll down|scroll down|go to sleep", 2), ("scroll down and open Slack", 1),
        ("scroll down|scroll down|open the second link", 2), ("scroll down to the comments section", 1)
    ]

    private func scrollTrial(_ phrase: (said: String, moves: Int), voice: String, scratch: URL) -> Trial? {
        let gap = [Float](repeating: 0, count: Int(0.16 * 48_000))
        var near: [Float] = []
        for part in phrase.said.split(separator: "|") {
            guard let said = VoicePipelineDiagnosisTests.say48k(String(part), voice: voice, scratch: scratch) else { return nil }
            let bounds = AppCapture.speechBounds(said, rate: 48_000)
            near += (near.isEmpty ? [] : gap) + said[max(0, bounds.0 - 480)..<min(said.count, bounds.1 + 960)]
        }
        var made = trial(group: "scroll", clip: "say:\(voice):\(phrase.said)", ref: phrase.said.replacingOccurrences(of: "|", with: ", "),
                         near: near, rate: 48_000, awake: true, mediaFrom: nil)
        made.expectedScrolls = phrase.moves
        return made
    }

    private func buildTrials(dir: URL, groups: Set<String>, limit: Int, scratch: URL) throws -> [Trial] {
        let manifest = try JSONDecoder().decode(EvalManifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        let core = manifest.clips.filter { $0.lang == "en" && $0.core == true }
        func audio(_ clip: EvalClip, wake: Bool = false) -> VoicePipelineDiagnosisTests.NativeAudio? {
            VoicePipelineDiagnosisTests.nativeAudio(for: clip, wake: wake, dir: dir, scratch: scratch)
        }
        func at48k(_ a: VoicePipelineDiagnosisTests.NativeAudio) -> [Float] {
            a.rate == 48_000 ? a.samples : AppCapture.resample(a.samples, from: a.rate, to: 48_000)
        }
        let owner = core.filter { $0.source == "owner" }
        let ownerWake = owner.filter { $0.ref.lowercased().hasPrefix("benson") }
        let ownerFollowUps = owner.filter { !$0.ref.lowercased().hasPrefix("benson") }
        // Two clips per accent, then sentences that sound like commands (a tutorial), six voices in turn.
        var perGroup: [String: Int] = [:]
        let conversation = core.filter { clip in
            guard clip.source == "edacc" else { return false }
            perGroup[clip.group, default: 0] += 1
            return perGroup[clip.group]! <= 2
        }
        let voices = core.filter { $0.source == "voices" }
        let tutorialIDs = ["c01", "c02", "c03", "c04", "c05", "c06", "c07", "c08", "t01", "t02", "t03", "t05",
                           "t06", "t07", "m03", "m05", "m07", "x04", "x05", "x06"]
        let speakers = ["Samantha", "Daniel", "Karen", "Moira", "Tessa", "Rishi"]
        func voiceClip(_ sentence: String, _ i: Int) -> EvalClip? {
            let name = speakers[i % speakers.count]
            return voices.first { $0.id.hasSuffix(":" + sentence) && ($0.speaker ?? "").hasPrefix(name) }
                ?? voices.first { $0.id.hasSuffix(":" + sentence) }
        }
        let tutorial = tutorialIDs.enumerated().compactMap { voiceClip($1, $0) }

        var trials: [Trial] = []
        func add(_ group: String, _ make: () -> [Trial]) {
            guard groups.contains(group) else { return }
            trials += make().prefix(limit)
        }

        add("video") {
            (conversation + tutorial).compactMap { clip in
                guard let a = audio(clip) else { return nil }
                return trial(group: "video", clip: clip.id, ref: clip.ref, near: [], rate: 48_000, awake: true,
                             far: at48k(a), farAt: Self.lead, mediaFrom: 0, cloud: true)
            }
        }
        add("late") {
            ownerFollowUps.prefix(12).enumerated().compactMap { i, clip in
                guard let a = audio(clip), i < conversation.count, let v = audio(conversation[i]) else { return nil }
                let near = at48k(a)
                let end = Self.lead + Double(AppCapture.speechBounds(near, rate: 48_000).1) / 48_000
                return trial(group: "late", clip: clip.id, ref: clip.ref, near: near, rate: 48_000, awake: true,
                             far: at48k(v), farAt: end + 0.75, mediaFrom: end + 0.5)
            }
        }
        add("reopen") {
            let okay = VoicePipelineDiagnosisTests.say48k("okay so", voice: "Tessa", scratch: scratch) ?? []
            return (0..<12).compactMap { i in
                // Three clips in a row, with no pause long enough to end a command.
                let clips = (0..<3).map { conversation[(i * 3 + $0) % conversation.count] }
                let far = clips.flatMap { clip in audio(clip).map { at48k($0) } ?? [] }
                guard far.count > 48_000 * 8 else { return nil }
                let opened = i >= 8
                let farAt = Self.lead + (opened ? 1.0 : 0)
                return trial(group: "reopen", clip: clips.map(\.id).joined(separator: "+"), ref: clips.map(\.ref).joined(separator: " "),
                             near: opened ? okay : [], rate: 48_000, awake: true, far: far, farAt: farAt,
                             mediaFrom: farAt + [-0.1, 0.4, 0.8, 1.2][i % 4])
            }
        }
        add("followup") {
            ownerFollowUps.compactMap { clip in
                audio(clip).map { trial(group: "followup", clip: clip.id, ref: clip.ref, near: $0.samples, rate: $0.rate,
                                        awake: true, mediaFrom: nil) }
            }
        }
        add("headphones") {
            ownerFollowUps.compactMap { clip in
                audio(clip).map { trial(group: "headphones", clip: clip.id, ref: clip.ref, near: $0.samples, rate: $0.rate,
                                        awake: true, mediaFrom: 0, headphones: true) }
            }
        }
        add("held") {
            ownerFollowUps.compactMap { clip in
                audio(clip).map { trial(group: "held", clip: clip.id, ref: clip.ref, near: at48k($0), rate: 48_000, awake: true,
                                        far: Self.music(seconds: 12, rate: 48_000), farAt: 0, farGain: 1, mediaFrom: 0) }
            }
        }
        let wakeClips = ownerWake + ["o03", "o06", "o10", "o13", "o19", "o26"].enumerated().compactMap { voiceClip($1, $0) }
        add("wakemusic") {
            wakeClips.compactMap { clip in
                guard let a = audio(clip, wake: clip.source == "voices") else { return nil }
                return trial(group: "wakemusic", clip: clip.id, ref: clip.ref, near: at48k(a), rate: 48_000, awake: true,
                             far: Self.music(seconds: 14, rate: 48_000), farAt: 0, farGain: 1, mediaFrom: 0)
            }
        }
        add("wakevideo") {
            wakeClips.enumerated().compactMap { i, clip in
                guard let a = audio(clip, wake: clip.source == "voices"), let v = audio(conversation[(i * 3) % conversation.count]) else { return nil }
                return trial(group: "wakevideo", clip: clip.id, ref: clip.ref, near: at48k(a), rate: 48_000, awake: true,
                             far: at48k(v), farAt: 0.1, farGain: 0.12, mediaFrom: 0)
            }
        }
        add("local") {
            Self.localPhrases.flatMap { phrase in
                ["Samantha", "Daniel", "Tessa"].compactMap { voice in
                    guard let s = VoicePipelineDiagnosisTests.say48k(phrase, voice: voice, scratch: scratch) else { return nil }
                    return trial(group: "local", clip: "say:\(voice):\(phrase)", ref: phrase, near: s, rate: 48_000, awake: true,
                                 far: Self.music(seconds: 7, rate: 48_000), farAt: 0, farGain: 1, mediaFrom: 0)
                }
            }
        }
        add("scroll") {
            Self.scrollPhrases.flatMap { phrase in
                ["Samantha", "Daniel", "Tessa", "Moira", "Rishi"].compactMap { scrollTrial(phrase, voice: $0, scratch: scratch) }
            }
        }
        add("wake") {
            let more = (1...32).filter { ![2, 30].contains($0) }.map { String(format: "o%02d", $0) }
                .enumerated().compactMap { voiceClip($1, $0) }
            return (ownerWake + more).compactMap { clip in
                audio(clip, wake: clip.source == "voices").map {
                    trial(group: "wake", clip: clip.id, ref: clip.ref, near: $0.samples, rate: $0.rate, awake: false, mediaFrom: nil)
                }
            }
        }
        return trials
    }

    // MARK: - Running

    func testOpenMicRig() async throws {
        guard let dirPath = env["BENSON_EVAL_DIR"], !dirPath.isEmpty, let outPath = env["BENSON_RIG_OUT"], !outPath.isEmpty else {
            throw XCTSkip("Set BENSON_EVAL_DIR and BENSON_RIG_OUT (see the speech tests)")
        }
        guard env["CFFIXED_USER_HOME"]?.isEmpty == false else {
            throw XCTSkip("Set CFFIXED_USER_HOME to a scratch folder, so the rig never touches the real settings")
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let state = AppState.shared
        state.enableChimes = false
        state.isWakeListeningEnabled = true
        state.hasGeminiDecisionKey = false
        state.hasJevKey = false
        state.parakeetModelChoice = .englishV2
        StatusPillController.shared.isDisplayEnabled = false
        ParakeetLocalSTT.setActiveChoice(.englishV2)
        ParakeetLocalSTT.shared.refreshInstallState()
        try XCTSkipUnless(ParakeetLocalSTT.isModelDownloaded(.englishV2), "Link TestData/models into the scratch home")
        SmartTurnController.shared.setEnabled(true)
        SileroVADController.shared.setEnabled(true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RefusingProtocol.self]
        CommandTranscriber.client = CloudTranscriptionClient(session: URLSession(configuration: config))
        CommandTranscriber.loadKey = { _ in "rig" }
        CommandTranscriber.isSecureFieldFocused = { false }

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("benson-rig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let groups = Set((env["BENSON_RIG_GROUPS"] ?? "video,late,reopen,followup,headphones,held,wakemusic,wakevideo,local,wake")
            .split(separator: ",").map(String.init))
        let limit = env["BENSON_RIG_LIMIT"].flatMap { Int($0) } ?? .max
        let trials = try buildTrials(dir: URL(fileURLWithPath: dirPath, isDirectory: true), groups: groups, limit: limit, scratch: scratch)

        let manager = WakeAndSTTManager.shared
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let started = await manager.startWithoutMicrophone(format: format)
        try XCTSkipUnless(started, "Earlybird did not start")
        ParakeetLocalSTT.shared.warmLoadIfInstalled()
        _ = await ParakeetLocalSTT.shared.transcribeDetailed(pcm16k: [Int16](repeating: 0, count: 16_000))
        let sink = manager.makeFileAudioSink()

        try FileManager.default.createDirectory(at: URL(fileURLWithPath: outPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try JSONLWriter(path: outPath)
        print("rig: \(trials.count) trials, smart turn \(SmartTurnController.shared.isReadyForInference), silero \(SileroVADController.shared.isReadyForAudioTap)")
        for (i, trial) in trials.enumerated() {
            let record = await run(trial, manager: manager, sink: sink)
            writer.write(record)
            if i % 10 == 0 { print("rig: \(i)/\(trials.count) \(trial.group)") }
        }
        writer.close()
        print("rig: wrote \(outPath)")
    }

    private func run(_ trial: Trial, manager: WakeAndSTTManager, sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void) async -> TrialRecord {
        let state = AppState.shared
        MediaRig.set(playing: false, headphones: false)
        manager.resetBetweenFiles()
        state.phase = .sleeping
        state.dismissReply()
        state.transcriptionMode = trial.cloud ? .cloud : .local
        state.hasOpenRouterKey = trial.cloud
        state.isSessionAwake = trial.awake
        LiveCaptionState.shared.clear()
        ShortAnswerWindow.close()
        // The quiet second before the trial: the reset settles and playback is noticed, as it would be in the app.
        MediaRig.set(playing: trial.mediaFrom == 0, headphones: trial.headphones)
        try? await Task.sleep(nanoseconds: 700_000_000)

        var record = TrialRecord(group: trial.group, clip: trial.clip, ref: trial.ref,
                                 speechStart: trial.speechStart, speechEnd: trial.speechEnd)
        let marker = "rig \(UUID().uuidString)"
        state.appendLog(marker)
        RefusingProtocol.calls.withLock { $0 = 0 }
        let begun = ContinuousClock.now
        func now() -> Double { Double(CommandTranscriber.milliseconds(since: begun)) / 1000 }
        manager.onCommandReady = { record.commands.append(Heard(at: now(), text: $0, openMic: $1)) }
        manager.onSteeringNote = { record.steering.append(Heard(at: now(), text: $0, openMic: $1)) }
        manager.onSpeculativeDraftReady = { record.drafts.append(Heard(at: now(), text: $0, openMic: $1)) }
        manager.onPerceptionWarmup = { record.warmups.append(Heard(at: now(), text: $0, openMic: false)) }
        manager.onSpeculativeTarget = { _ in record.preopens += 1 }
        manager.onLiveScroll = { record.scrolls.append(Heard(at: now(), text: "\($0.direction) \($0.magnitude)", openMic: true)) }
        record.expectedScrolls = trial.expectedScrolls
        let liveWords = Task { @MainActor in
            var last = state.lastHeardPreview
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000)
                let heard = state.lastHeardPreview
                if heard != last { record.live.append(Heard(at: now(), text: heard, openMic: true)); last = heard }
            }
        }
        let caption = LiveCaptionState.shared
        let watcher = caption.$confirmedText.combineLatest(caption.$uncertainText)
            .removeDuplicates { $0 == $1 }
            .sink { record.captions.append(Caption(at: now(), confirmed: $0, uncertain: $1)) }

        let cpu0 = MemoryProbe.cpuMs()
        let feeder = Self.feed(trial.audio, rate: trial.rate, to: sink)
        if let from = trial.mediaFrom, from > 0 {
            try? await Task.sleep(nanoseconds: UInt64(from * 1_000_000_000))
            MediaRig.set(playing: true, headphones: trial.headphones)
        }
        await feeder.value
        try? await Task.sleep(nanoseconds: 350_000_000)
        record.cpuMs = MemoryProbe.cpuMs() - cpu0
        record.seconds = now()
        watcher.cancel()
        liveWords.cancel()
        record.cloudCalls = RefusingProtocol.calls.withLock { $0 }
        if let start = state.recentLog.lastIndex(where: { $0.contains(marker) }) {
            record.log = Array(state.recentLog[(start + 1)...])
        }
        return record
    }

    /// 1,024-frame buffers at the pace a microphone delivers them, off the main actor.
    private nonisolated static func feed(_ samples: [Float], rate: Double, to sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
            let start = ContinuousClock.now
            var offset = 0
            while offset < samples.count {
                let n = min(1_024, samples.count - offset)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
                buffer.frameLength = AVAudioFrameCount(n)
                samples.withUnsafeBufferPointer { src in
                    buffer.floatChannelData![0].update(from: src.baseAddress!.advanced(by: offset), count: n)
                }
                offset += n
                try? await Task.sleep(until: start + .seconds(Double(offset) / rate), clock: .continuous)
                sink(buffer)
            }
        }
    }
}

/// What the loop is told about playback: another app's stream, to the speakers or to headphones, judged by the same
/// rule as a real device.
@MainActor
enum MediaRig {
    static func set(playing: Bool, headphones: Bool) {
        let device = headphones
            ? AudioOutputProbe.Device(name: "AirPods Pro", transport: kAudioDeviceTransportTypeBluetooth)
            : AudioOutputProbe.Device(name: "MacBook Pro Speakers", transport: kAudioDeviceTransportTypeBuiltIn, volume: 0.5)
        let heard = playing && AudioOutputProbe.isHeardInTheRoom(device)
        MediaPlaybackMonitor.shared.setProbe { .init(playing: heard, app: heard ? "com.example.browser" : nil) }
    }
}

/// Refuses every request without touching the network, and counts them.
final class RefusingProtocol: URLProtocol, @unchecked Sendable {
    static let calls = OSAllocatedUnfairLock(initialState: 0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.calls.withLock { $0 += 1 }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
