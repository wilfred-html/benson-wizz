import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

// Smart waiting between steps: after an action, Benson moves on as soon as the screen has settled instead
// of sleeping a fixed time, and notices at once when a click changed nothing.
//
// Two cheap local signals are combined:
// - accessibility notifications from the frontmost app (value, focus, layout, created and destroyed
//   elements, windows, menus, web page loads), through one AXObserver per app;
// - the frames of the live ScreenCaptureKit stream Benson already keeps (about 1280 px wide, 12 frames a
//   second while acting), compared by the rectangles the compositor reports as changed.
// Changes that are only the pointer moving, or that sit where the screen was already moving before the
// step (a playing video, a spinner), are left out.
//
// `SettlePolicy` and `SettleChangeClassifier` are pure and unit-tested; `SettleDetector` feeds them.

// MARK: - When the last input went out

/// Uptime of the last synthetic input Benson sent (a mouse or key event, or an accessibility press), so a
/// settle window starts when the app was actually acted on, not when the step began.
public enum InputClock {
    private static let last = OSAllocatedUnfairLock<Double>(initialState: 0)

    public static func noteInput(at uptime: Double = ProcessInfo.processInfo.systemUptime) {
        last.withLock { $0 = max($0, uptime) }
    }

    public static var lastInputUptime: Double { last.withLock { $0 } }
}

// MARK: - Settings

/// No visible setting: a hidden UserDefaults key, default on, kept as a rollback
/// (`defaults write <bundle id> jarvis.smartWaiting -bool NO` brings back the fixed waits).
public enum SmartWaiting {
    public static let defaultsKey = "jarvis.smartWaiting"

    /// Default on.
    public static var isOn: Bool { (UserDefaults.standard.object(forKey: defaultsKey) as? Bool) ?? true }
}

// MARK: - Pure rules

/// How long to wait after one kind of step.
public struct SettleProfile: Sendable, Equatable {
    /// No relevant change for this long counts as settled.
    public var quietMs: Int
    /// Nothing at all changed for this long after the action: stop waiting (and, with `judgesEffect`, report
    /// that the step changed nothing).
    public var firstChangeMs: Int
    /// Never wait longer than this after the action, even while the screen keeps changing.
    public var maxMs: Int
    /// Never call it settled earlier than this after the action.
    public var minMs: Int
    /// Whether "nothing changed" means the step had no effect (clicks and presses), or only that there was
    /// nothing to wait for (keys, typing, scrolling).
    public var judgesEffect: Bool

    public init(quietMs: Int, firstChangeMs: Int, maxMs: Int, minMs: Int = 0, judgesEffect: Bool = false) {
        self.quietMs = quietMs
        self.firstChangeMs = firstChangeMs
        self.maxMs = maxMs
        self.minMs = minMs
        self.judgesEffect = judgesEffect
    }

    /// A pointer click or a press: most apps answer within a frame or two; a click that did nothing has
    /// shown no change by 320 ms. A sheet or menu animation keeps changing, so it is waited out (to 1.2 s).
    public static let click = SettleProfile(quietMs: 90, firstChangeMs: 320, maxMs: 1200, judgesEffect: true)
    /// Right after a click or press: only whether it did anything. Ends at the first change (or after 320 ms
    /// without one); waiting for the screen to go quiet happens before the next step that needs it.
    public static let effect = SettleProfile(quietMs: 0, firstChangeMs: 320, maxMs: 320, judgesEffect: true)
    /// Before keys or typing: keystrokes queue in the app and go to whatever has focus, so the screen does not
    /// have to stop moving first; only a change the previous step started has to have begun.
    public static let beforeKeys = SettleProfile(quietMs: 0, firstChangeMs: 40, maxMs: 120)
    /// Keys and shortcuts often change nothing visible (Cmd+S on a saved file), so silence is not a miss.
    public static let key = SettleProfile(quietMs: 90, firstChangeMs: 160, maxMs: 1000)
    public static let typing = SettleProfile(quietMs: 70, firstChangeMs: 120, maxMs: 800)
    public static let scroll = SettleProfile(quietMs: 100, firstChangeMs: 160, maxMs: 800)
    /// Hover: controls that fade in (video scrubbers, tooltips).
    public static let hover = SettleProfile(quietMs: 90, firstChangeMs: 180, maxMs: 700)
    /// Before the next screenshot, after the batch ran. Capped at 350 ms after the step: a menu or window that
    /// is still fading out does not need to be gone from the picture.
    public static let screenshot = SettleProfile(quietMs: 110, firstChangeMs: 160, maxMs: 350)
    /// Opening an app or a page: launching can take a second before anything shows. Not used before the
    /// screenshot after opening: measured on TextEdit, System Settings and Safari, a fully quiet window came
    /// 0.4 to 0.7 s later than the old settle wait, so that wait stays (see `JarvisOrchestrator`).
    public static let navigation = SettleProfile(quietMs: 150, firstChangeMs: 1500, maxMs: 2000)
    /// Switching to a tab that is already open.
    public static let tabSwitch = SettleProfile(quietMs: 90, firstChangeMs: 200, maxMs: 800)

    public static func forOp(_ op: String) -> SettleProfile? {
        switch op {
        case "click", "double_click", "ocr_click", "press", "ax_press": return .click
        case "right_click", "ax_menu", "drag": return .click.withoutEffectCheck
        case "hotkey", "key": return .key
        case "type_text", "replace_selection", "ax_set_value": return .typing
        case "scroll": return .scroll
        case "hover": return .hover
        case "open_app", "open_url": return .navigation
        case "applescript", "shell", "cdp_eval": return .key
        default: return nil
        }
    }

    /// The wait before `nextOp` after a step of kind `op`: keys and typing only need the previous step to have
    /// started changing things; pointer steps need the screen to be still, so they hit what is really there.
    public static func beforeNext(_ nextOp: String, after op: String) -> SettleProfile {
        let keyboard: Set<String> = ["type_text", "replace_selection", "key", "hotkey"]
        if keyboard.contains(nextOp) { return .beforeKeys }
        return forOp(op)?.withoutEffectCheck ?? .key
    }

    public var withoutEffectCheck: SettleProfile {
        var p = self
        p.judgesEffect = false
        return p
    }
}

/// One observed change, in milliseconds after the action.
public struct SettleSignal: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// An accessibility notification from the app, or another app coming to the front.
        case accessibility
        /// Pixels changed somewhere other than under the pointer or where the screen was already moving.
        case pixels
        /// Only the pointer moved (or changed shape) on screen.
        case pointer
        /// Only regions that were already moving before the step changed.
        case background
        /// The compositor confirmed a frame with no change.
        case idle
    }

    public let ms: Int
    public let kind: Kind

    public init(ms: Int, kind: Kind) {
        self.ms = ms
        self.kind = kind
    }

    public var isRelevant: Bool { kind == .accessibility || kind == .pixels }
}

public enum SettleDecision: Sendable, Equatable {
    /// Keep waiting, at most until this many ms after the action.
    case wait(untilMs: Int)
    /// Changed, then stayed quiet.
    case settled(atMs: Int, firstChangeMs: Int)
    /// Nothing relevant changed within the profile's window.
    case nothingChanged(atMs: Int)
    /// Still changing at the cap.
    case capped(atMs: Int, firstChangeMs: Int)
}

public enum SettlePolicy {
    /// An idle frame this long after the last change confirms the screen stopped (one frame at 12 fps is 83 ms).
    public static let idleConfirmMs = 40

    /// Decides from the signals seen so far, `nowMs` after the action.
    public static func decide(signals: [SettleSignal], nowMs: Int, profile: SettleProfile) -> SettleDecision {
        let relevant = signals.filter(\.isRelevant).map(\.ms).filter { $0 >= 0 }
        guard let first = relevant.min(), let last = relevant.max() else {
            if nowMs >= profile.firstChangeMs || nowMs >= profile.maxMs {
                return .nothingChanged(atMs: nowMs)
            }
            return .wait(untilMs: min(profile.firstChangeMs, profile.maxMs))
        }
        if nowMs >= profile.maxMs { return .capped(atMs: nowMs, firstChangeMs: first) }
        let quietFor = nowMs - last
        let idleAfter = signals.contains { $0.kind == .idle && $0.ms - last >= idleConfirmMs }
        let lastAX = signals.filter { $0.kind == .accessibility }.map(\.ms).max() ?? -1_000_000
        let idleConfirms = idleAfter && quietFor >= idleConfirmMs && nowMs - lastAX >= idleConfirmMs
        if (quietFor >= profile.quietMs || idleConfirms) && nowMs >= profile.minMs {
            return .settled(atMs: nowMs, firstChangeMs: first)
        }
        let until = max(last + profile.quietMs, profile.minMs)
        return .wait(untilMs: min(until, profile.maxMs))
    }
}

/// Sorts the rectangles of one changed frame into pointer, background and real changes.
public enum SettleChangeClassifier {
    /// Tight pointer footprint (used only when cursor rendering is included in frames).
    /// When `SCStream` captures with `showsCursor = false`, `streamShowsCursor = false` disables
    /// pointer exclusion completely so small checkbox/toggle clicks right under the cursor are never swallowed.
    public static let pointerRadius: CGFloat = 26
    public static let pointerMaxSide: CGFloat = 44
    /// Margin around regions that were moving before the step.
    public static let backgroundMargin: CGFloat = 6

    /// A blinking text caret: a thin upright sliver. It blinks twice a second wherever text has focus, so it is
    /// never a step's effect (moving it shows up as a selection change in accessibility).
    public static func isCaret(_ rect: CGRect) -> Bool {
        rect.width <= 6 && rect.height >= 6 && rect.height <= 48
    }

    /// Shortest distance from `p` to the segment `a`-`b`.
    static func distance(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// True when `rect` is small and sits on the pointer's path (`path` is the pointer's positions in order).
    public static func isPointer(_ rect: CGRect, path: [CGPoint]) -> Bool {
        guard !path.isEmpty, rect.width <= pointerMaxSide, rect.height <= pointerMaxSide else { return false }
        let c = CGPoint(x: rect.midX, y: rect.midY)
        if path.count == 1 { return hypot(c.x - path[0].x, c.y - path[0].y) <= pointerRadius }
        for i in 0..<(path.count - 1) where distance(c, toSegment: path[i], path[i + 1]) <= pointerRadius {
            return true
        }
        return false
    }

    /// How close to where the pointer acted a change still counts when it is outside the app's windows (a
    /// popover or tooltip drawn just past the edge).
    public static let nearActionRadius: CGFloat = 120

    /// `rects` nil means the compositor did not say what changed: counts as a real change. `focus` is the
    /// acting app's windows: changes elsewhere on screen (another app's text streaming in, a clock) are
    /// background. nil or empty means the whole screen counts.
    /// Pass `streamShowsCursor: false` when `SCStream` excludes the cursor so small UI controls under the
    /// pointer (checkboxes, toggles, radios) count as real `.pixels` changes.
    public static func classify(
        rects: [CGRect]?,
        pointerPath: [CGPoint],
        background: [CGRect],
        focus: [CGRect]? = nil,
        streamShowsCursor: Bool = true
    ) -> SettleSignal.Kind {
        guard let rects else { return .pixels }
        let windows = (focus?.isEmpty ?? true) ? nil : focus
        var sawPointer = false
        var sawBackground = false
        for r in rects where r.width > 0 && r.height > 0 {
            if streamShowsCursor && isPointer(r, path: pointerPath) {
                sawPointer = true
            } else if isCaret(r) {
                sawBackground = true
            } else if background.contains(where: { $0.insetBy(dx: -backgroundMargin, dy: -backgroundMargin).contains(r) }) {
                sawBackground = true
            } else if let windows,
                      !windows.contains(where: { $0.insetBy(dx: -4, dy: -4).intersects(r) }),
                      !(pointerPath.last.map { p in hypot(r.midX - p.x, r.midY - p.y) <= nearActionRadius } ?? false) {
                sawBackground = true
            } else {
                return .pixels
            }
        }
        if sawPointer { return .pointer }
        if sawBackground { return .background }
        return .idle
    }

    /// Frames a region must change in, before a step, to count as already moving (a video or a spinner, not a
    /// list that updated once or twice).
    public static let movingMinFrames = 4

    /// Merges the changed rectangles of frames before a step into the few regions that kept moving.
    public static func movingRegions(_ frames: [[CGRect]], pointerPath: [CGPoint], maxRegions: Int = 8,
                                     minFrames: Int = movingMinFrames) -> [CGRect] {
        var regions: [(rect: CGRect, frames: Int, lastFrame: Int)] = []
        for (f, rects) in frames.enumerated() {
            for r in rects where r.width > 0 && r.height > 0 && !isPointer(r, path: pointerPath) && !isCaret(r) {
                if let i = regions.firstIndex(where: { $0.rect.insetBy(dx: -24, dy: -24).intersects(r) }) {
                    regions[i].rect = regions[i].rect.union(r)
                    if regions[i].lastFrame != f {
                        regions[i].frames += 1
                        regions[i].lastFrame = f
                    }
                } else {
                    regions.append((r, 1, f))
                }
            }
        }
        let moving = regions.filter { $0.frames >= minFrames }.map(\.rect)
        if moving.count > maxRegions {
            // Too much movement to describe: treat the union as moving.
            return [moving.dropFirst().reduce(moving[0]) { $0.union($1) }]
        }
        return moving
    }
}

/// What one settle wait saw, for the step result and the latency log.
public struct SettleOutcome: Sendable, Equatable {
    public enum Result: String, Sendable, Equatable, Codable {
        case settled
        case nothingChanged = "nothing changed"
        case capped
        /// No live screen stream for that display: the caller falls back to its fixed wait.
        case noSignal = "no signal"
    }

    public let result: Result
    /// Time actually spent waiting in this call.
    public let waitedMs: Int
    /// From the action to the decision.
    public let sinceActionMs: Int
    public let firstChangeMs: Int?
    /// Last relevant change seen, in ms after the action.
    public let lastChangeMs: Int?
    public let accessibilityEvents: Int
    public let pixelEvents: Int

    public init(result: Result, waitedMs: Int, sinceActionMs: Int, firstChangeMs: Int?, lastChangeMs: Int? = nil,
                accessibilityEvents: Int, pixelEvents: Int) {
        self.result = result
        self.waitedMs = waitedMs
        self.sinceActionMs = sinceActionMs
        self.firstChangeMs = firstChangeMs
        self.lastChangeMs = lastChangeMs
        self.accessibilityEvents = accessibilityEvents
        self.pixelEvents = pixelEvents
    }

    public static let noSignal = SettleOutcome(result: .noSignal, waitedMs: 0, sinceActionMs: 0, firstChangeMs: nil, accessibilityEvents: 0, pixelEvents: 0)
}

// MARK: - Accessibility notifications

/// Accessibility notifications from one app at a time, on a thread of its own.
final class AXChangeObserver: @unchecked Sendable {
    static let notifications: [String] = [
        kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXValueChangedNotification, kAXCreatedNotification, kAXUIElementDestroyedNotification,
        kAXWindowCreatedNotification, kAXWindowMiniaturizedNotification, kAXSelectedTextChangedNotification,
        kAXSelectedChildrenChangedNotification, kAXSelectedRowsChangedNotification, kAXTitleChangedNotification,
        kAXMenuOpenedNotification, kAXMenuClosedNotification, kAXLayoutChangedNotification, kAXRowCountChangedNotification,
        kAXSheetCreatedNotification, kAXDrawerCreatedNotification,
        "AXExpandedChanged", "AXLoadComplete", "AXLayoutComplete", "AXElementBusyChanged"
    ]

    private struct Entry {
        let observer: AXObserver
        let app: AXUIElement
        var registered: Int
        var lastUsed: Double
    }

    private let lock = NSLock()
    private var entries: [pid_t: Entry] = [:]
    private var runLoop: CFRunLoop?
    private let ready = DispatchSemaphore(value: 0)
    private var thread: Thread?
    let onNotification: @Sendable (pid_t, String) -> Void

    init(onNotification: @escaping @Sendable (pid_t, String) -> Void) {
        self.onNotification = onNotification
    }

    private func startThreadIfNeeded() -> CFRunLoop? {
        lock.lock()
        if let runLoop { lock.unlock(); return runLoop }
        if thread == nil {
            let t = Thread { [weak self] in
                guard let self else { return }
                let rl = CFRunLoopGetCurrent()
                self.lock.lock()
                self.runLoop = rl
                self.lock.unlock()
                self.ready.signal()
                // A timer far in the future keeps the run loop alive while no observer is attached.
                let keepAlive = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 1e9, 1e9, 0, 0) { _ in }
                CFRunLoopAddTimer(rl, keepAlive, .defaultMode)
                while true {
                    CFRunLoopRunInMode(.defaultMode, 1e9, false)
                }
            }
            t.name = "com.kenveroworks.benson.settle.ax"
            t.qualityOfService = .userInteractive
            thread = t
            lock.unlock()
            t.start()
        } else {
            lock.unlock()
        }
        _ = ready.wait(timeout: .now() + 0.5)
        lock.lock()
        defer { lock.unlock() }
        return runLoop
    }

    /// Whether notifications from `pid` are being received. Registers on first use (a few ms).
    @discardableResult
    func ensureObserving(pid: pid_t) -> Bool {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if var e = entries[pid] {
            e.lastUsed = now
            entries[pid] = e
            lock.unlock()
            return e.registered > 0
        }
        lock.unlock()
        guard let rl = startThreadIfNeeded() else { return false }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, name, refcon in
            guard let refcon else { return }
            let box = Unmanaged<PIDBox>.fromOpaque(refcon).takeUnretainedValue()
            box.owner?.onNotification(box.pid, name as String)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        // Retained for good: a callback may still be running on the observer thread when an entry is dropped.
        // One small object per app observed.
        let box = PIDBox(pid: pid, owner: self)
        let refcon = Unmanaged.passRetained(box).toOpaque()
        var registered = 0
        for name in Self.notifications {
            let err = AXObserverAddNotification(observer, app, name as CFString, refcon)
            if err == .success || err == .notificationAlreadyRegistered { registered += 1 }
            // An app that does not answer would cost the messaging timeout for every name.
            if err == .cannotComplete { break }
        }
        CFRunLoopAddSource(rl, AXObserverGetRunLoopSource(observer), .defaultMode)
        CFRunLoopWakeUp(rl)
        lock.lock()
        entries[pid] = Entry(observer: observer, app: app, registered: registered, lastUsed: now)
        // Keep the four most recent apps.
        if entries.count > 4, let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            if let e = entries.removeValue(forKey: oldest) {
                CFRunLoopRemoveSource(rl, AXObserverGetRunLoopSource(e.observer), .defaultMode)
            }
        }
        lock.unlock()
        return registered > 0
    }

    /// Drops the observer for an app that quit.
    func forget(pid: pid_t) {
        lock.lock()
        let e = entries.removeValue(forKey: pid)
        let rl = runLoop
        lock.unlock()
        if let e, let rl {
            CFRunLoopRemoveSource(rl, AXObserverGetRunLoopSource(e.observer), .defaultMode)
        }
    }

    private final class PIDBox {
        let pid: pid_t
        weak var owner: AXChangeObserver?
        init(pid: pid_t, owner: AXChangeObserver) {
            self.pid = pid
            self.owner = owner
        }
    }
}

// MARK: - The detector

/// Watches accessibility notifications and screen frames, and answers "has the screen settled since this
/// step?" without polling.
public final class SettleDetector: @unchecked Sendable {
    public static let shared = SettleDetector()

    /// Where and when a step began.
    public struct Mark: Sendable {
        public let uptime: Double
        public let pid: pid_t
        public let pointer: CGPoint
        /// Where a pointer step sends the real pointer (nil for keys and accessibility presses).
        public let actionPoint: CGPoint?
        public let moving: [CGRect]
        public let pixelsAvailable: Bool
        public let accessibilityAvailable: Bool
        /// When the step finished. A step that sends no input of its own (opening a page or an app) is timed
        /// from here, also when the wait for it comes later.
        public var actedAt: Double?
    }

    private struct PixelRecord {
        let uptime: Double
        /// Changed rectangles in global points; nil when the compositor did not say.
        let rects: [CGRect]?
        let idle: Bool
    }

    private struct AXRecord {
        let uptime: Double
        let pid: pid_t
        let name: String
    }

    private let lock = NSLock()
    private var pixels: [PixelRecord] = []
    private var axEvents: [AXRecord] = []
    private var listenerID: UUID?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var activations: [(uptime: Double, pid: pid_t)] = []
    private var activationObserver: NSObjectProtocol?
    private lazy var ax = AXChangeObserver { [weak self] pid, name in self?.recordAX(pid: pid, name: name) }

    /// Kept for about this long.
    private static let historySeconds: Double = 8
    /// Frames before a step that define the regions already moving.
    private static let movingWindowSeconds: Double = 0.7

    private init() {}

    static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    /// Starts listening to the live screen stream and app switches. Cheap, safe to call repeatedly.
    public func start() {
        lock.lock()
        let needsListener = listenerID == nil
        let needsActivation = activationObserver == nil
        lock.unlock()
        if needsListener {
            let id = ScreenVisionEngine.shared.addFrameListener { [weak self] change in
                self?.recordFrame(change)
            }
            lock.lock()
            listenerID = id
            lock.unlock()
        }
        if needsActivation {
            let obs = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier ?? 0
                self?.recordActivation(pid: pid)
            }
            lock.lock()
            activationObserver = obs
            lock.unlock()
        }
    }

    private func trim(_ now: Double) {
        let cutoff = now - Self.historySeconds
        if let first = pixels.first, first.uptime < cutoff { pixels.removeAll { $0.uptime < cutoff } }
        if let first = axEvents.first, first.uptime < cutoff { axEvents.removeAll { $0.uptime < cutoff } }
        if let first = activations.first, first.uptime < cutoff { activations.removeAll { $0.uptime < cutoff } }
        if axEvents.count > 2000 { axEvents.removeFirst(axEvents.count - 2000) }
    }

    private func wakeWaiters() {
        lock.lock()
        let w = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for c in w { c.resume() }
    }

    private func recordFrame(_ change: LiveFrameChange) {
        let now = Self.now()
        lock.lock()
        pixels.append(PixelRecord(uptime: change.uptime, rects: change.changedRects, idle: change.isIdle))
        trim(now)
        lock.unlock()
        wakeWaiters()
    }

    private func recordAX(pid: pid_t, name: String) {
        let now = Self.now()
        lock.lock()
        axEvents.append(AXRecord(uptime: now, pid: pid, name: name))
        trim(now)
        lock.unlock()
        wakeWaiters()
    }

    private func recordActivation(pid: pid_t) {
        let now = Self.now()
        lock.lock()
        activations.append((now, pid))
        lock.unlock()
        wakeWaiters()
    }

    /// Whether the live stream is running for the display that holds `point`. (A still screen sends few
    /// frames, so a quiet stream is not a stopped one.)
    public func pixelsAvailable(at point: CGPoint?) -> Bool {
        let status = ScreenVisionEngine.shared.liveStreamStatus()
        guard status.running, !status.bounds.isEmpty else { return false }
        if let point, !status.bounds.contains(point) { return false }
        return true
    }

    /// Notes the start of a step: the frontmost app is observed from here on, and the regions moving right
    /// now are remembered so they do not count as the step's effect.
    /// `trackMoving: false` counts every change, also where the screen is moving right now (a page that is
    /// still painting).
    public func mark(actionPoint: CGPoint? = nil, trackMoving: Bool = true) -> Mark {
        start()
        let now = Self.now()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let axOK = ax.ensureObserving(pid: front)
        let pointer = CGEvent(source: nil)?.location ?? .zero
        let pixelsOK = pixelsAvailable(at: actionPoint ?? pointer)
        var moving: [CGRect] = []
        if trackMoving {
            lock.lock()
            let recent = pixels.filter { !$0.idle && $0.uptime >= now - Self.movingWindowSeconds && $0.uptime <= now }
            lock.unlock()
            moving = SettleChangeClassifier.movingRegions(recent.compactMap(\.rects), pointerPath: [pointer])
        }
        return Mark(uptime: now, pid: front, pointer: pointer, actionPoint: actionPoint, moving: moving,
                    pixelsAvailable: pixelsOK, accessibilityAvailable: axOK, actedAt: nil)
    }

    /// The screen was already moving when the step at `mark` began (a playing video, a page streaming in), so a change
    /// after it is not proof that the step did it.
    public func wasBusy(before mark: Mark) -> Bool {
        if !mark.moving.isEmpty { return true }
        lock.lock()
        defer { lock.unlock() }
        return axEvents.filter { $0.pid == mark.pid && $0.uptime <= mark.uptime && $0.uptime > mark.uptime - 1.5 }.count >= 4
    }

    /// On-screen windows of `pids` (global points, top-left origin). Menus and popovers count: they are windows
    /// of the app too. The desktop is left out.
    public static func windowFrames(of pids: Set<pid_t>) -> [CGRect] {
        let pids = pids.filter { $0 > 0 }
        guard !pids.isEmpty,
              let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { w in
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pids.contains(pid),
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  r.width > 4, r.height > 4 else { return nil }
            return r
        }
    }

    /// The signals since `t0` for `mark`, in ms after `t0`.
    private func signals(for mark: Mark, from t0: Double, pointerNow: CGPoint) -> (signals: [SettleSignal], ax: Int, px: Int) {
        var path = [mark.pointer]
        if let a = mark.actionPoint { path.append(a) }
        path.append(pointerNow)
        // The app in front now: after a step that brought another app forward, the one left behind no longer counts.
        let frontNow = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let focus = Self.windowFrames(of: [frontNow > 0 ? frontNow : mark.pid])
        lock.lock()
        let px = pixels.filter { $0.uptime > t0 }
        let axs = axEvents.filter { $0.uptime > t0 && ($0.pid == mark.pid || mark.pid == 0) }
        let acts = activations.filter { $0.uptime > t0 && $0.pid != mark.pid }
        lock.unlock()
        var out: [SettleSignal] = []
        var pixelCount = 0
        for r in px {
            let ms = Int(((r.uptime - t0) * 1000).rounded())
            if r.idle {
                out.append(SettleSignal(ms: ms, kind: .idle))
                continue
            }
            let kind = SettleChangeClassifier.classify(
                rects: r.rects,
                pointerPath: path,
                background: mark.moving,
                focus: focus,
                streamShowsCursor: false
            )
            if kind == .pixels { pixelCount += 1 }
            out.append(SettleSignal(ms: ms, kind: kind))
        }
        for a in axs { out.append(SettleSignal(ms: Int(((a.uptime - t0) * 1000).rounded()), kind: .accessibility)) }
        for a in acts { out.append(SettleSignal(ms: Int(((a.uptime - t0) * 1000).rounded()), kind: .accessibility)) }
        return (out, axs.count + acts.count, pixelCount)
    }

    /// What was seen since the step at `mark` began, one line per signal (for tests and diagnostics).
    func debugSignals(after mark: Mark) -> [String] {
        let t0 = Self.actionUptime(for: mark, fallback: Self.now())
        let pointerNow = CGEvent(source: nil)?.location ?? mark.pointer
        let (sigs, _, _) = signals(for: mark, from: t0, pointerNow: pointerNow)
        lock.lock()
        let names = axEvents.filter { $0.uptime > t0 }.map { "\(Int((($0.uptime - t0) * 1000).rounded())) ax \($0.name) pid \($0.pid)" }
        let raw = pixels.filter { $0.uptime > t0 && !$0.idle }.map { r in
            "\(Int(((r.uptime - t0) * 1000).rounded())) rects " + (r.rects.map { $0.map { "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))" }.joined(separator: " ") } ?? "unknown")
        }
        lock.unlock()
        let focus = Self.windowFrames(of: [NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0])
            .map { "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))" }.joined(separator: " ")
        return sigs.filter { $0.kind != .accessibility }.map { "\($0.ms) \($0.kind.rawValue)" } + names + raw
            + ["pointer \(Int(mark.pointer.x)),\(Int(mark.pointer.y)) -> \(Int(pointerNow.x)),\(Int(pointerNow.y)) windows \(focus)"]
    }

    /// When the step acted: its last input after the mark, else when it finished, else `fallback`.
    public static func actionUptime(for mark: Mark, fallback: Double) -> Double {
        let input = InputClock.lastInputUptime
        if input >= mark.uptime { return input }
        return max(mark.uptime, mark.actedAt ?? fallback)
    }

    /// Waits until the screen has settled after the step that began at `mark`. Returns at once when it
    /// already has. `noSignal` when the live screen stream is not running for that display.
    public func wait(after mark: Mark, profile: SettleProfile, startedAt fallback: Double? = nil) async -> SettleOutcome {
        let callStart = Self.now()
        guard mark.pixelsAvailable else { return .noSignal }
        let t0 = Self.actionUptime(for: mark, fallback: fallback ?? callStart)
        ScreenVisionEngine.shared.beginSettleBoost()
        defer { ScreenVisionEngine.shared.endSettleBoost() }
        while true {
            let now = Self.now()
            let nowMs = Int(((now - t0) * 1000).rounded())
            let pointerNow = CGEvent(source: nil)?.location ?? mark.pointer
            let (sigs, axCount, pxCount) = signals(for: mark, from: t0, pointerNow: pointerNow)
            let decision = SettlePolicy.decide(signals: sigs, nowMs: nowMs, profile: profile)
            func outcome(_ r: SettleOutcome.Result, first: Int?) -> SettleOutcome {
                SettleOutcome(result: r, waitedMs: max(0, Int(((Self.now() - callStart) * 1000).rounded())),
                              sinceActionMs: max(0, nowMs), firstChangeMs: first,
                              lastChangeMs: sigs.filter(\.isRelevant).map(\.ms).max(),
                              accessibilityEvents: axCount, pixelEvents: pxCount)
            }
            switch decision {
            case .settled(_, let first): return outcome(.settled, first: first)
            case .capped(_, let first): return outcome(.capped, first: first)
            case .nothingChanged: return outcome(.nothingChanged, first: nil)
            case .wait(let untilMs):
                if Task.isCancelled { return outcome(.capped, first: sigs.filter(\.isRelevant).map(\.ms).min()) }
                let remaining = max(1, untilMs - nowMs)
                await nextEvent(timeoutMs: remaining)
            }
        }
    }

    /// Waits for the next frame or notification, or `timeoutMs`.
    public func nextEvent(timeoutMs: Int) async {
        guard timeoutMs > 0, !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                waiters[id] = c
                lock.unlock()
                Task.detached(priority: .userInitiated) { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                    self?.resume(id)
                }
            }
        } onCancel: {
            self.resume(id)
        }
    }

    private func resume(_ id: UUID) {
        lock.lock()
        let c = waiters.removeValue(forKey: id)
        lock.unlock()
        c?.resume()
    }

    /// Waits until something relevant changes after `since` (a notification from the frontmost app, or
    /// pixels away from the pointer), or `timeoutMs`. For polling loops such as `wait_for`, so they look
    /// again as soon as the screen changes instead of on a fixed beat.
    @discardableResult
    public func waitForChange(since: Double, timeoutMs: Int) async -> Bool {
        let deadline = Self.now() + Double(timeoutMs) / 1000
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        ax.ensureObserving(pid: pid)
        let pointer = CGEvent(source: nil)?.location ?? .zero
        while !Task.isCancelled {
            let focus = Self.windowFrames(of: [pid])
            if changedSince(since, pid: pid, pointer: pointer, focus: focus) { return true }
            let left = Int(((deadline - Self.now()) * 1000).rounded())
            if left <= 0 { return false }
            await nextEvent(timeoutMs: left)
        }
        return false
    }

    private func changedSince(_ since: Double, pid: pid_t, pointer: CGPoint, focus: [CGRect]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return axEvents.contains { $0.uptime > since && $0.pid == pid }
            || activations.contains { $0.uptime > since }
            || pixels.contains { r in
                r.uptime > since && !r.idle
                    && SettleChangeClassifier.classify(rects: r.rects, pointerPath: [pointer], background: [], focus: focus, streamShowsCursor: false) == .pixels
            }
    }

    /// Starts receiving notifications from `pid` (a few ms the first time).
    public func observe(pid: pid_t) {
        start()
        ax.ensureObserving(pid: pid)
    }

    /// Waits for a "page loaded" notification from `pid` after `since`, or `timeoutMs`. True when one came.
    public func waitForPageLoadNotice(since: Double, pid: pid_t, timeoutMs: Int) async -> Bool {
        let deadline = Self.now() + Double(timeoutMs) / 1000
        while !Task.isCancelled {
            if sawPageLoad(since: since, pid: pid) { return true }
            let left = Int(((deadline - Self.now()) * 1000).rounded())
            if left <= 0 { return false }
            await nextEvent(timeoutMs: left)
        }
        return false
    }

    /// Whether a web page in the frontmost app reported it finished loading after `since`.
    public func sawPageLoad(since: Double, pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return axEvents.contains { $0.uptime > since && $0.pid == pid && $0.name == "AXLoadComplete" }
    }
}

/// One frame of the live stream, as the settle detector sees it.
public struct LiveFrameChange: Sendable {
    /// When the frame was shown (uptime seconds).
    public let uptime: Double
    /// Changed rectangles in global points (top-left origin); nil when the compositor did not say.
    public let changedRects: [CGRect]?
    /// The compositor confirmed nothing changed.
    public let isIdle: Bool

    public init(uptime: Double, changedRects: [CGRect]?, isIdle: Bool) {
        self.uptime = uptime
        self.changedRects = changedRects
        self.isIdle = isIdle
    }
}
