import CoreAudio
import Foundation
import os

// The open mic while something plays. After a command the microphone stays open for follow-ups, and it hears a
// video, a call or music through the speakers as well as the user. Nothing in the audio says which is which, so while
// another app plays sound the microphone can hear, only speech that names Benson counts, plus a one-breath local
// command ("pause", "volume up"). `OpenMicMediaPolicy` decides, from plain values; `MediaPlaybackMonitor` knows what
// is playing; `WakeAndSTTManager` keeps everything else from leaving the voice loop.

// MARK: - Policy

/// A stretch of time (system uptime, seconds) in which another app played sound the microphone can hear.
public struct PlaybackInterval: Equatable, Sendable {
    public var start: Double
    /// Nil while it still plays.
    public var end: Double?
    /// The app, for the activity log.
    public var app: String?

    public init(start: Double, end: Double? = nil, app: String? = nil) {
        self.start = start
        self.end = end
        self.app = app
    }
}

public enum OpenMicMediaPolicy {
    /// Shorter sounds are alerts, not something that talks: they hold nothing back once they are over.
    public static let shortSoundSeconds = 1.5
    /// Playback noticed this long after speech began was already on: a stream opens before its first word, and it
    /// is only looked for a few times a second.
    public static let onsetSlackSeconds = 0.5
    /// Speech that begins this soon after playback ended may still be its last word.
    public static let releaseTailSeconds = 0.25
    /// When playback starts while the user is talking, what they said counts if they finish within this long.
    public static let lateStartGraceSeconds = 0.6
    /// After Benson pressed pause, the app may keep its silent stream open (browsers do for ten seconds). Speech
    /// counts again once the microphone has heard nothing for this long.
    public static let ownPauseQuietSeconds = 1.2
    /// Speech without the wake word is only looked at as a local command up to this many words.
    public static let maxLocalCommandWords = 5

    public enum Verdict: Equatable, Sendable {
        /// The user's own speech, as far as playback is concerned.
        case open
        /// May be what the speakers play: it needs the wake word.
        case held
    }

    /// Whether speech that began at `speechStart` and is being judged at `now` may come from the speakers.
    public static func verdict(speechStart: Double, now: Double, playback: [PlaybackInterval]) -> Verdict {
        for interval in playback {
            let end = interval.end ?? now
            guard interval.start < now, end > speechStart - releaseTailSeconds else { continue }
            if let ended = interval.end, ended - interval.start < shortSoundSeconds { continue }
            if interval.start <= speechStart + onsetSlackSeconds { return .held }
            if end - interval.start > lateStartGraceSeconds { return .held }
        }
        return .open
    }

    /// Playback as it stands after Benson itself pressed pause at `pausedAt`: over, once the microphone stayed
    /// quiet from then until this speech began. `onsets` are the times it heard speech begin since the pause.
    public static func afterOwnPause(
        _ playback: [PlaybackInterval],
        pausedAt: Double?,
        onsets: [Double],
        speechStart: Double
    ) -> [PlaybackInterval] {
        guard let pausedAt, speechStart - pausedAt >= ownPauseQuietSeconds else { return playback }
        // The word "pause" itself and the last sound in the room come within moments of the key press.
        let soundSince = onsets.contains { $0 > pausedAt + 0.4 && $0 < speechStart - 0.05 }
        guard !soundSince else { return playback }
        return playback.map { interval in
            guard interval.start <= pausedAt, (interval.end ?? .infinity) > pausedAt else { return interval }
            return PlaybackInterval(start: interval.start, end: pausedAt, app: interval.app)
        }
    }

    // MARK: Local commands

    /// The commands that still work without the wake word: playback, sound, the view, and moving between tabs, each
    /// handled on this Mac by `JarvisOrchestrator.tryLocalFastPath`. Commands that type, paste, submit, save, close or
    /// open something are left out: a video can say "enter" or "close tab" too.
    public static let localCommands: Set<String> = [
        "pause", "play", "resume", "unpause", "pause video", "resume video", "play video", "unpause video",
        "pause the video", "play the video", "pause music", "resume music", "play music", "pause playback",
        "resume playback",
        "next track", "next song", "skip track", "skip song", "previous track", "previous song", "last track", "last song",
        "skip forward", "skip ahead", "skip 10 seconds", "forward 10 seconds",
        "rewind", "rewind 10 seconds", "skip back", "go back 10 seconds", "back 10 seconds",
        "full screen", "fullscreen", "go full screen", "make it full screen", "enter full screen", "exit full screen",
        "leave full screen",
        "captions", "captions on", "captions off", "toggle captions", "subtitles on", "subtitles off", "toggle subtitles",
        "volume up", "turn it up", "louder", "increase volume", "volume down", "turn it down", "quieter", "decrease volume",
        "mute", "mute audio", "mute sound", "unmute", "unmute audio",
        "brightness up", "brighter", "increase brightness", "brightness down", "dimmer", "decrease brightness",
        "scroll down", "scroll up", "page down", "page up", "zoom in", "zoom out", "reset zoom",
        "next tab", "previous tab"
    ]

    /// Said about something that plays, these stop it: the play/pause key.
    static let stopPlaying: Set<String> = ["stop", "stop it", "stop the video", "stop video", "stop the music", "stop music", "stop playing"]

    /// The local command `text` is, whole, or nil. Politeness around it is ignored; any other word is not.
    public static func localCommand(in text: String) -> String? {
        var words = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .map { $0 == "ten" ? "10" : String($0) }
        if words.first == "please" { words.removeFirst() }
        if words.count > 2, ["can", "could"].contains(words[0]), words[1] == "you" { words.removeFirst(2) }
        if let last = words.last, words.count > 1, ["please", "now"].contains(last) { words.removeLast() }
        guard !words.isEmpty, words.count <= maxLocalCommandWords else { return nil }
        let phrase = words.joined(separator: " ")
        if stopPlaying.contains(phrase) { return "pause" }
        return localCommands.contains(phrase) ? phrase : nil
    }
}

/// What was playing, newest last. Only the last minute matters.
struct PlaybackHistory: Sendable {
    private(set) var intervals: [PlaybackInterval] = []
    private var lastSampleAt: Double?

    var isPlaying: Bool { intervals.last.map { $0.end == nil } ?? false }

    /// Records one look at the speakers. True when playing started or stopped.
    mutating func record(playing: Bool, app: String?, now: Double) -> Bool {
        defer { lastSampleAt = now }
        if playing == isPlaying { return false }
        if playing {
            if let last = intervals.last, let end = last.end, now - end < 1 {
                // A gap between two sounds of the same thing (an ad, the next video).
                intervals[intervals.count - 1].end = nil
            } else {
                // It began after the last look. On the first look it may have been on for hours.
                intervals.append(PlaybackInterval(start: lastSampleAt ?? 0, app: app))
            }
        } else {
            intervals[intervals.count - 1].end = now
        }
        intervals.removeAll { ($0.end ?? now) < now - 60 }
        return true
    }
}

// MARK: - What is playing

/// Watches whether another app plays sound this Mac's microphone can hear, with no permission prompt, while the open
/// mic needs to know. It asks Core Audio which processes run output (macOS 14.2 and later), so Benson's own replies,
/// chimes and echo canceller do not count, and which device they play to, so headphones do not count either. That says
/// a stream is open, not that it is loud. When echo cancellation is on, Benson already hears what the Mac plays, and a
/// silent stream does not count.
public final class MediaPlaybackMonitor: @unchecked Sendable {
    public static let shared = MediaPlaybackMonitor()

    public struct Sample: Equatable, Sendable {
        public var playing: Bool
        public var app: String?

        public init(playing: Bool, app: String? = nil) {
            self.playing = playing
            self.app = app
        }
    }

    /// Looking takes about 1 ms.
    static let intervalSeconds = 0.2

    private let queue = DispatchQueue(label: "com.kenveroworks.benson.mediaplayback", qos: .utility)
    private let history = OSAllocatedUnfairLock(initialState: PlaybackHistory())
    private let look: OSAllocatedUnfairLock<@Sendable () -> Sample>
    private let changed = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)
    /// Touched on `queue` only.
    private var timer: DispatchSourceTimer?

    init(look: @escaping @Sendable () -> Sample = { AudioOutputProbe.shared.sample() }) {
        self.look = OSAllocatedUnfairLock(initialState: look)
    }

    /// Replaces the look at Core Audio (tests).
    func setProbe(_ probe: @escaping @Sendable () -> Sample) {
        look.withLock { $0 = probe }
    }

    /// Called off the main actor when playing starts or stops, and with false when watching ends.
    func onChange(_ handler: @escaping @Sendable (Bool) -> Void) {
        changed.withLock { $0 = handler }
    }

    /// Watches while the open mic is on; nothing runs otherwise.
    public func setActive(_ active: Bool) {
        queue.async { [weak self] in
            guard let self, active != (self.timer != nil) else { return }
            if active {
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now(), repeating: Self.intervalSeconds, leeway: .milliseconds(40))
                timer.setEventHandler { [weak self] in self?.tick() }
                self.timer = timer
                timer.resume()
            } else {
                self.timer?.cancel()
                self.timer = nil
                let wasPlaying = self.history.withLock { h -> Bool in
                    let playing = h.isPlaying
                    h = PlaybackHistory()
                    return playing
                }
                if wasPlaying { self.changed.withLock { $0 }?(false) }
            }
        }
    }

    func tick(now: Double = ProcessInfo.processInfo.systemUptime) {
        let sample = look.withLock { $0 }()
        let didChange = history.withLock { $0.record(playing: sample.playing, app: sample.app, now: now) }
        if didChange { changed.withLock { $0 }?(sample.playing) }
    }

    public var isPlaying: Bool { history.withLock { $0.isPlaying } }

    public func playback() -> [PlaybackInterval] { history.withLock { $0.intervals } }
}

// MARK: - Core Audio

/// One look at who plays sound, and where to.
final class AudioOutputProbe: @unchecked Sendable {
    static let shared = AudioOutputProbe()

    /// A process with an output stream running.
    struct RunningOutput: Equatable, Sendable {
        var pid: Int32
        var bundleID: String
        /// Devices it plays to; empty when Core Audio does not say (then the default output counts).
        var devices: [UInt32]
    }

    /// What decides whether the microphone hears a device.
    struct Device: Equatable, Sendable {
        var name: String
        var transport: UInt32
        /// Something is plugged into the headphone jack.
        var isHeadphoneJack = false
        var volume: Float?
        var muted = false
    }

    /// Alert sounds and the Mac's own voice (which reads Benson's replies) are not something to talk over.
    static let ignoredBundleIDs: Set<String> = [
        "systemsoundserverd", "com.apple.PowerChime", "com.apple.loginwindow", "com.apple.notificationcenterui",
        "com.apple.usernotificationsd"
    ]

    static func isIgnored(bundleID: String, pid: Int32, ownPID: Int32) -> Bool {
        pid == ownPID
            || ignoredBundleIDs.contains(bundleID)
            || bundleID.hasPrefix("com.kenveroworks.benson")
            || bundleID.hasPrefix("com.apple.speech.")
    }

    /// Whether a microphone in the room hears what this device plays: not headphones, not muted, not nearly silent.
    /// Bluetooth is taken for headphones unless its name says it is a speaker; a virtual device passes sound on to
    /// another app, which is looked at itself.
    static func isHeardInTheRoom(_ device: Device) -> Bool {
        if device.muted { return false }
        if let volume = device.volume, volume < 0.06 { return false }
        if device.isHeadphoneJack { return false }
        let name = device.name.lowercased()
        if ["airpods", "headphone", "headset", "earpods", "earbuds", "beats"].contains(where: name.contains),
           !name.contains("beats pill") {
            return false
        }
        switch device.transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            let speakers = ["speaker", "soundlink", "soundbar", "boombox", "boom", "homepod", "sonos", "jbl flip", "jbl charge",
                            "jbl go", "jbl xtreme", "beats pill", "echo", "stanmore", "acton", "emberton"]
            return speakers.contains(where: name.contains)
        case kAudioDeviceTransportTypeVirtual:
            return false
        default:
            return true
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private struct State: Sendable {
        var lastLoudAt = -1.0
    }

    /// How long a quiet moment between two sentences may last before a stream Benson can hear counts as silent.
    static let quietSeconds = 1.0

    func sample() -> MediaPlaybackMonitor.Sample {
        let now = ProcessInfo.processInfo.systemUptime
        guard let app = Self.audibleApp() else { return .init(playing: false) }
        // With echo cancellation on, what the Mac plays is already here: an open but silent stream does not count.
        // A tap that has never carried any sound was refused the permission, and says nothing.
        let loopback = SystemAudioLoopback.shared
        if loopback.isRunning, loopback.hasCarriedSound {
            let loud = loopback.readRecent(count: 4_000).rms >= 0.002
            let heard = state.withLock { s -> Bool in
                if loud { s.lastLoudAt = now }
                return now - s.lastLoudAt <= Self.quietSeconds
            }
            guard heard else { return .init(playing: false) }
        }
        return .init(playing: true, app: app.isEmpty ? nil : app)
    }

    /// The app playing sound into the room (an empty name when unknown), or nil.
    private static func audibleApp() -> String? {
        let fallbackDevice = objectProperty(systemObject, kAudioHardwarePropertyDefaultOutputDevice)
        guard #available(macOS 14.2, *) else {
            // Only the device can be asked here. It cannot tell Benson's own sound from others', so while Benson
            // itself runs the device nothing is assumed.
            guard let device = fallbackDevice,
                  uint32(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1,
                  uint32(device, kAudioDevicePropertyDeviceIsRunning) != 1,
                  isHeardInTheRoom(describe(device)) else { return nil }
            return ""
        }
        let own = ProcessInfo.processInfo.processIdentifier
        for process in runningOutputs() where !isIgnored(bundleID: process.bundleID, pid: process.pid, ownPID: own) {
            let devices = process.devices.isEmpty ? [fallbackDevice].compactMap { $0 } : process.devices
            if devices.contains(where: { isHeardInTheRoom(describe($0)) }) { return process.bundleID }
        }
        return nil
    }

    @available(macOS 14.2, *)
    private static func runningOutputs() -> [RunningOutput] {
        objectList(systemObject, kAudioHardwarePropertyProcessObjectList).compactMap { object in
            guard uint32(object, kAudioProcessPropertyIsRunningOutput) == 1 else { return nil }
            return RunningOutput(
                pid: Int32(bitPattern: uint32(object, kAudioProcessPropertyPID) ?? 0),
                bundleID: string(object, kAudioProcessPropertyBundleID) ?? "",
                devices: objectList(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            )
        }
    }

    private static func describe(_ device: AudioObjectID) -> Device {
        Device(
            name: string(device, kAudioObjectPropertyName) ?? "",
            transport: uint32(device, kAudioDevicePropertyTransportType) ?? 0,
            // 'hdpn'
            isHeadphoneJack: uint32(device, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput) == 0x6864_706E,
            // 'vmvc': the volume the slider shows.
            volume: float32(device, 0x766D_7663, scope: kAudioObjectPropertyScopeOutput),
            muted: uint32(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput) == 1
        )
    }

    // MARK: Properties

    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var addr = address(selector, scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectHasProperty(object, &addr),
              AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func float32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> Float? {
        var addr = address(selector, scope)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(object, &addr),
              AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func objectProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        uint32(object, selector).flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector, kAudioObjectPropertyScopeGlobal)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectHasProperty(object, &addr),
              withUnsafeMutablePointer(to: &ref, { AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0) }) == noErr else {
            return nil
        }
        return ref?.takeRetainedValue() as String?
    }

    private static func objectList(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }
}
