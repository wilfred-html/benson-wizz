import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Puts one window on the left half, on the right half or across the screen, and reports what the window did.
///
/// macOS answers "done" to a request to move a full-screen window and then ignores it, and an app may refuse a size or
/// put its window back. So a full-screen window leaves full screen first, and the window's own frame decides whether it
/// worked.
public enum WindowArranger {

    public enum Layout: String, Sendable, Equatable {
        case left, right, maximize

        /// "left", "right half", "tile left", "full": what a model or a saved skill may write.
        public init?(_ raw: String) {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: " ") {
            case "left", "left half", "tile left", "snap left": self = .left
            case "right", "right half", "tile right", "snap right": self = .right
            case "max", "maximize", "maximise", "full", "fill", "zoom": self = .maximize
            default: return nil
            }
        }

        /// Where the window belongs in `area`, the screen without the menu bar and the Dock.
        public func frame(in area: CGRect) -> CGRect {
            let half = (area.width / 2).rounded(.down)
            switch self {
            case .left: return CGRect(x: area.minX, y: area.minY, width: half, height: area.height)
            case .right: return CGRect(x: area.minX + half, y: area.minY, width: area.width - half, height: area.height)
            case .maximize: return area
            }
        }

        var place: String {
            switch self {
            case .left: return "on the left half"
            case .right: return "on the right half"
            case .maximize: return "across the screen"
            }
        }
    }

    public struct WindowState: Equatable, Sendable {
        /// Top-left display coordinates, like the accessibility interface's own.
        public var frame: CGRect
        /// The window is in macOS full screen, or the screen in front still belongs to a full-screen app.
        public var isFullScreen: Bool

        public init(frame: CGRect, isFullScreen: Bool = false) {
            self.frame = frame
            self.isFullScreen = isFullScreen
        }
    }

    public enum Outcome: Equatable, Sendable {
        case arranged(leftFullScreen: Bool)
        /// On its side, with a size of its own: wider than the half it was given, or a window that can't grow.
        case ownSize(CGRect)
        case noWindow
        case stillFullScreen
        case didNotMove(CGRect)
        case interrupted

        public var worked: Bool {
            switch self {
            case .arranged, .ownSize: return true
            case .noWindow, .stillFullScreen, .didNotMove, .interrupted: return false
            }
        }

        /// Said when a spoken "tile left" did not work; nothing is said when it did.
        public func reply(app: String) -> String {
            switch self {
            case .arranged, .ownSize, .interrupted: return ""
            case .noWindow: return "\(app) has no window to move."
            case .stillFullScreen: return "I couldn't get \(app) out of full screen."
            case .didNotMove: return "\(app) didn't let me move its window."
            }
        }

        /// The result line a model reads.
        public func detail(_ layout: Layout, app: String) -> String {
            switch self {
            case .arranged(let leftFullScreen):
                return "\(app) is \(layout.place) now (checked)" + (leftFullScreen ? ", out of full screen" : "")
            case .ownSize(let frame):
                return "\(app) is \(layout.place) now (checked), but keeps its own size: \(Int(frame.width))x\(Int(frame.height))"
            case .noWindow: return "\(app) has no window to arrange"
            case .stillFullScreen: return "\(app) did not leave full screen, so its window can't be moved"
            case .didNotMove(let frame):
                return "\(app)'s window did not move: it is still at \(Int(frame.minX)),\(Int(frame.minY)), \(Int(frame.width))x\(Int(frame.height))"
            case .interrupted: return "stopped before \(app) was arranged"
            }
        }
    }

    /// Benson is only the bar at the top of the screen, so there is nothing of its own to put on a side.
    public static func isBenson(_ target: String) -> Bool {
        ["benson", "benson.app", "jarvis"].contains(target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// How far an edge may be off: terminals round to whole characters, and tiled windows may keep a margin.
    static let tolerance: CGFloat = 24
    /// Leaving full screen is an animation of about a second.
    static let leaveFullScreenSeconds = 4.0
    static let tries = 3

    static func fits(_ frame: CGRect, _ wanted: CGRect) -> Bool {
        abs(frame.minX - wanted.minX) <= tolerance && abs(frame.maxX - wanted.maxX) <= tolerance
            && abs(frame.minY - wanted.minY) <= tolerance && abs(frame.maxY - wanted.maxY) <= tolerance
    }

    /// On the side it was asked to be on, whatever its size.
    static func isInPlace(_ frame: CGRect, _ layout: Layout, area: CGRect) -> Bool {
        guard abs(frame.minY - area.minY) <= tolerance else { return false }
        switch layout {
        case .left, .maximize: return abs(frame.minX - area.minX) <= tolerance
        case .right:
            return abs(frame.maxX - area.maxX) <= tolerance
                || (abs(frame.minX - layout.frame(in: area).minX) <= tolerance && frame.maxX <= area.maxX + tolerance)
        }
    }

    @MainActor
    public static func run(_ layout: Layout, on window: WindowActing) async -> Outcome {
        guard var now = await window.state() else { return .noWindow }
        let wasFullScreen = now.isFullScreen
        if wasFullScreen {
            guard await window.leaveFullScreen() else { return .stillFullScreen }
            var polls = 0
            while now.isFullScreen {
                guard Double(polls) * 0.1 < leaveFullScreenSeconds else { return .stillFullScreen }
                await window.pause(seconds: 0.1)
                polls += 1
                if window.isInterrupted() { return .interrupted }
                // Asked while macOS was still sliding to the window's Space, it is ignored: ask again.
                if polls % 15 == 0 { _ = await window.leaveFullScreen() }
                guard let next = await window.state() else { continue }
                now = next
            }
        }

        // Only now: a full-screen Space has another visible area.
        let area = await window.visibleArea()
        let wanted = layout.frame(in: area)
        for attempt in 1...tries {
            if window.isInterrupted() { return .interrupted }
            if attempt == tries { await window.tileWithSystem(layout) } else { await window.place(wanted) }
            guard let settled = await settle(on: wanted, window: window) else { return .noWindow }
            now = settled
            if fits(now.frame, wanted) { return .arranged(leftFullScreen: wasFullScreen) }
            // A window with a smallest width: against the edge of its side instead of over the end of the screen.
            if layout == .right, now.frame.width > wanted.width + tolerance {
                await window.place(CGRect(x: max(area.minX, area.maxX - now.frame.width), y: area.minY,
                                          width: now.frame.width, height: area.height))
                await window.pause(seconds: 0.05)
                now = await window.state() ?? now
            }
            if isInPlace(now.frame, layout, area: area), attempt > 1 { return .ownSize(now.frame) }
        }
        return .didNotMove(now.frame)
    }

    /// Reads the frame until it fits, and once more a moment later: some apps put their window back.
    @MainActor
    private static func settle(on wanted: CGRect, window: WindowActing) async -> WindowState? {
        var last = await window.state()
        for _ in 0..<6 {
            if let state = last, fits(state.frame, wanted) {
                await window.pause(seconds: 0.12)
                guard let again = await window.state() else { return state }
                if fits(again.frame, wanted) { return again }
                last = again
            }
            await window.pause(seconds: 0.05)
            last = await window.state() ?? last
        }
        return last
    }
}

/// The window being arranged, and what can be done to it.
@MainActor
public protocol WindowActing {
    func state() async -> WindowArranger.WindowState?
    func leaveFullScreen() async -> Bool
    func visibleArea() async -> CGRect
    func place(_ frame: CGRect) async
    /// macOS's own tiling, for a window that ignores a direct move.
    func tileWithSystem(_ layout: WindowArranger.Layout) async
    func isInterrupted() -> Bool
    func pause(seconds: Double) async
}

/// A real window, held on to while it leaves full screen and changes Space.
@MainActor
struct LiveWindow: WindowActing {
    private let app: Element
    private let window: Element
    private let pid: pid_t

    /// Accessibility elements are safe to use from any thread.
    private struct Element: @unchecked Sendable { let value: AXUIElement }

    /// The same, once the app has a window: one that was just opened may take a few seconds.
    static func waitFor(pid: pid_t, title: String? = nil, seconds: Double) async -> LiveWindow? {
        for _ in 0...Int(seconds / 0.1) {
            if let window = await find(pid: pid, title: title) { return window }
            if Task.isCancelled { return nil }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// The window of `pid` with `title`, or the one it is using.
    static func find(pid: pid_t, title: String? = nil) async -> LiveWindow? {
        await Task.detached(priority: .userInitiated) { () -> (Element, Element)? in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.5)
            func windows() -> [AXUIElement] {
                var ref: CFTypeRef?
                guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success else { return [] }
                return (ref as? [AXUIElement]) ?? []
            }
            if let title, !title.isEmpty,
               let named = windows().first(where: { text($0, kAXTitleAttribute).caseInsensitiveCompare(title) == .orderedSame }) {
                return (Element(value: app), Element(value: named))
            }
            for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
                var ref: CFTypeRef?
                if AXUIElementCopyAttributeValue(app, attribute as CFString, &ref) == .success,
                   let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                    let element = ref as! AXUIElement
                    if text(element, kAXRoleAttribute) == kAXWindowRole { return (Element(value: app), Element(value: element)) }
                }
            }
            return windows().first { text($0, kAXSubroleAttribute) == kAXStandardWindowSubrole }.map { (Element(value: app), Element(value: $0)) }
        }.value.map { LiveWindow(app: $0.0, window: $0.1, pid: pid) }
    }

    func state() async -> WindowArranger.WindowState? {
        let window = self.window
        return await Task.detached(priority: .userInitiated) { () -> WindowArranger.WindowState? in
            AXUIElementSetMessagingTimeout(window.value, 0.4)
            guard let frame = Self.frame(window.value) else { return nil }
            var ref: CFTypeRef?
            let full = AXUIElementCopyAttributeValue(window.value, "AXFullScreen" as CFString, &ref) == .success && (ref as? Bool) == true
            return .init(frame: frame, isFullScreen: full || SpaceProbe.isFullScreenSpaceInFront())
        }.value
    }

    func leaveFullScreen() async -> Bool {
        let window = self.window
        return await Task.detached(priority: .userInitiated) {
            var ref: CFTypeRef?
            // Another app's full-screen Space may be in front while this window is an ordinary one.
            if AXUIElementCopyAttributeValue(window.value, "AXFullScreen" as CFString, &ref) == .success, (ref as? Bool) == true {
                return AXUIElementSetAttributeValue(window.value, "AXFullScreen" as CFString, kCFBooleanFalse) == .success
            }
            return AXUIElementPerformAction(window.value, kAXRaiseAction as CFString) == .success
        }.value
    }

    func visibleArea() async -> CGRect {
        let window = self.window
        let frame = await Task.detached(priority: .userInitiated) { Self.frame(window.value) }.value
        let screens = NSScreen.screens
        let primaryHeight = screens.first?.frame.height ?? 900
        func topLeft(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height) }
        let center = frame.map { CGPoint(x: $0.midX, y: $0.midY) }
        let screen = center.flatMap { c in screens.first { topLeft($0.frame).contains(c) } } ?? NSScreen.main ?? screens.first
        return screen.map { topLeft($0.visibleFrame) } ?? CGRect(x: 0, y: 25, width: 1440, height: 875)
    }

    func place(_ frame: CGRect) async {
        let app = self.app, window = self.window
        await Task.detached(priority: .userInitiated) { Self.set(frame, window: window.value, app: app.value) }.value
    }

    nonisolated static func set(_ frame: CGRect, window: AXUIElement, app: AXUIElement) {
        var origin = frame.origin
        var size = frame.size
        guard let position = AXValueCreate(.cgPoint, &origin), let extent = AXValueCreate(.cgSize, &size) else { return }
        // While this is on, Chromium and Electron animate towards the new frame, or fight it.
        let enhanced = "AXEnhancedUserInterface" as CFString
        var ref: CFTypeRef?
        let wasEnhanced = AXUIElementCopyAttributeValue(app, enhanced, &ref) == .success && (ref as? Bool) == true
        if wasEnhanced { _ = AXUIElementSetAttributeValue(app, enhanced, kCFBooleanFalse) }
        _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, extent)
        // Again: near the edge of the screen the size may have been cut to what fitted before the move.
        _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, extent)
        if wasEnhanced { _ = AXUIElementSetAttributeValue(app, enhanced, kCFBooleanTrue) }
    }

    func tileWithSystem(_ layout: WindowArranger.Layout) async {
        // The shortcut goes to the app in front.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        await Task.detached(priority: .userInitiated) { InputInjector.shared.pressTilingShortcut(layout) }.value
    }

    func isInterrupted() -> Bool { Task.isCancelled }

    func pause(seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private nonisolated static func text(_ element: AXUIElement, _ attribute: String) -> String {
        var ref: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success ? (ref as? String ?? "") : ""
    }

    private nonisolated static func frame(_ window: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &origin), AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
