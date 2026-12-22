import AppKit
import ApplicationServices
import Contacts
import CoreGraphics
import EventKit
import Foundation

/// Deterministic native macOS tools (windows, Shortcuts, Calendar, Reminders, Contacts, System Settings).
/// Every tool enforces Privacy Shield filtering and handles denied macOS TCC permissions cleanly without blocking.
public enum NativeOSTools {
    public struct WindowSummary: Sendable, Equatable {
        public let windowID: CGWindowID
        public let pid: pid_t
        public let appName: String
        public let bundleID: String
        public let title: String
        public let bounds: CGRect

        public init(windowID: CGWindowID, pid: pid_t, appName: String, bundleID: String, title: String, bounds: CGRect) {
            self.windowID = windowID
            self.pid = pid
            self.appName = appName
            self.bundleID = bundleID
            self.title = title
            self.bounds = bounds
        }
    }

    // MARK: - Window Tools (CGWindowListCopyWindowInfo + AXRaise)

    /// Lists visible standard on-screen windows (excluding Privacy Shield hidden apps, security prompts, and Benson itself),
    /// or with `otherSpaces` the ones on other desktops and in full-screen Spaces too.
    public static func listWindows(
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true,
        limit: Int = 24,
        otherSpaces: Bool = false
    ) -> [WindowSummary] {
        let which: CGWindowListOption = otherSpaces ? [.optionAll, .excludeDesktopElements] : [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(which, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let ownPID = getpid()
        var out: [WindowSummary] = []
        for entry in rawList {
            guard out.count < limit else { break }
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }
            guard let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid > 0, pid != ownPID else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 60, bounds.height >= 40 else { continue }

            let app = NSRunningApplication(processIdentifier: pid)
            let appName = (entry[kCGWindowOwnerName as String] as? String) ?? app?.localizedName ?? ""
            let bundleID = app?.bundleIdentifier ?? ""
            if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) { continue }
            if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(
                appName: appName,
                bundleID: bundleID,
                userExcludedApps: excludedAppNames
            ) { continue }

            let wid = CGWindowID((entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0)
            let title = (entry[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(WindowSummary(
                windowID: wid,
                pid: pid,
                appName: appName,
                bundleID: bundleID,
                title: title,
                bounds: bounds
            ))
        }
        return out
    }

    public static func formatWindowList(_ windows: [WindowSummary], redactSecrets: Bool = true) -> String {
        guard !windows.isEmpty else { return "No visible application windows found." }
        let lines = windows.enumerated().map { idx, w -> String in
            let rawTitle = w.title.isEmpty ? "(untitled)" : w.title
            let safeTitle = redactSecrets ? PrivacyRedactor.redactText(rawTitle) : rawTitle
            return "\(idx + 1). \(w.appName): \"\(safeTitle.prefix(80))\" (\(Int(w.bounds.width))x\(Int(w.bounds.height)))"
        }
        return "OPEN WINDOWS (\(windows.count)):\n" + lines.joined(separator: "\n")
    }

    /// The window `query` names: its title or app, whole, then in part.
    static func bestWindow(matching query: String, in windows: [WindowSummary]) -> WindowSummary? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        return windows.first(where: { $0.title.lowercased() == q || $0.appName.lowercased() == q })
            ?? windows.first(where: { $0.title.lowercased().contains(q) })
            ?? windows.first(where: { $0.appName.lowercased().contains(q) })
            ?? windows.first(where: { "\($0.appName) \($0.title)".lowercased().contains(q) })
    }

    /// Focuses an open window matching `query` (by app name or window title) via `NSRunningApplication.activate()` + `kAXRaiseAction`.
    public static func focusWindow(
        matching query: String,
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> ToolExecResult {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return ToolExecResult(ok: false, output: "Missing window query") }
        let windows = listWindows(excludedAppNames: excludedAppNames, privacyShieldEnabled: privacyShieldEnabled, limit: 40)
        guard let target = bestWindow(matching: q, in: windows) else {
            return ToolExecResult(ok: false, output: "No open window matching \"\(query.prefix(60))\"")
        }
        if let app = NSRunningApplication(processIdentifier: target.pid) {
            app.activate()
        }
        if AccessibilityEngine.shared.isTrusted(prompt: false) {
            let appEl = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(appEl, 0.20)
            var winsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
               let axWins = winsRef as? [AXUIElement] {
                for axWin in axWins {
                    var titleRef: CFTypeRef?
                    let axTitle = (AXUIElementCopyAttributeValue(axWin, kAXTitleAttribute as CFString, &titleRef) == .success)
                        ? (titleRef as? String ?? "")
                        : ""
                    if !target.title.isEmpty && axTitle.caseInsensitiveCompare(target.title) == .orderedSame {
                        _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                        break
                    } else if !q.isEmpty && axTitle.lowercased().contains(q) {
                        _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                        break
                    }
                }
            }
        }
        let label = target.title.isEmpty ? target.appName : "\(target.appName): \"\(target.title.prefix(60))\""
        return ToolExecResult(ok: true, output: "Focused window: \(label)")
    }

    // MARK: - Apple Shortcuts (/usr/bin/shortcuts)

    public static func listShortcuts() async -> ToolExecResult {
        await runDirectProcess(executable: "/usr/bin/shortcuts", arguments: ["list"], timeoutSeconds: 6.0)
    }

    public static func runShortcut(named name: String, inputText: String? = nil) async -> ToolExecResult {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-"), !trimmed.contains("\0") else {
            return ToolExecResult(ok: false, output: "Invalid shortcut name")
        }
        var args = ["run", trimmed]
        var tempInputURL: URL? = nil
        if let inputText, !inputText.isEmpty {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("benson-shortcut-input-\(UUID().uuidString).txt")
            if (try? inputText.write(to: tmp, atomically: true, encoding: .utf8)) != nil {
                tempInputURL = tmp
                args.append(contentsOf: ["--input-path", tmp.path])
            }
        }
        defer {
            if let tempInputURL { try? FileManager.default.removeItem(at: tempInputURL) }
        }
        return await runDirectProcess(executable: "/usr/bin/shortcuts", arguments: args, timeoutSeconds: 20.0)
    }

    // MARK: - System Settings Deep Links

    private static let settingsPaneURLMap: [String: String] = [
        "wifi": "x-apple.systempreferences:com.apple.wifi-settings-extension",
        "wi-fi": "x-apple.systempreferences:com.apple.wifi-settings-extension",
        "bluetooth": "x-apple.systempreferences:com.apple.BluetoothSettings",
        "network": "x-apple.systempreferences:com.apple.Network-Settings.extension",
        "sound": "x-apple.systempreferences:com.apple.Sound-Settings.extension",
        "audio": "x-apple.systempreferences:com.apple.Sound-Settings.extension",
        "display": "x-apple.systempreferences:com.apple.Displays-Settings.extension",
        "displays": "x-apple.systempreferences:com.apple.Displays-Settings.extension",
        "notifications": "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
        "focus": "x-apple.systempreferences:com.apple.Focus-Settings.extension",
        "appearance": "x-apple.systempreferences:com.apple.Appearance-Settings.extension",
        "battery": "x-apple.systempreferences:com.apple.Battery-Settings.extension",
        "keyboard": "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
        "trackpad": "x-apple.systempreferences:com.apple.Trackpad-Settings.extension",
        "mouse": "x-apple.systempreferences:com.apple.Mouse-Settings.extension",
        "general": "x-apple.systempreferences:com.apple.systempreferences.GeneralSettings",
        "software update": "x-apple.systempreferences:com.apple.Software-Update-Settings.extension",
        "privacy": "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
        "security": "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
        "accessibility": "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
        "screen recording": "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture",
        "microphone": "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone",
        "camera": "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Camera",
        "wallpaper": "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension",
        "desktop": "x-apple.systempreferences:com.apple.Desktop-Settings.extension",
        "dock": "x-apple.systempreferences:com.apple.Desktop-Settings.extension",
        "users": "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension"
    ]

    public static func systemSettingsURL(forPane pane: String) -> URL? {
        let key = pane.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        if let exact = settingsPaneURLMap[key] {
            return URL(string: exact)
        }
        if let matched = settingsPaneURLMap.first(where: { key.contains($0.key) || $0.key.contains(key) }) {
            return URL(string: matched.value)
        }
        return nil
    }

    @MainActor
    public static func openSystemSettings(pane: String) -> ToolExecResult {
        guard let url = systemSettingsURL(forPane: pane) else {
            return ToolExecResult(ok: false, output: "Unknown System Settings pane \"\(pane)\". Try wifi, bluetooth, sound, displays, keyboard, privacy, accessibility, or battery.")
        }
        let ok = NSWorkspace.shared.open(url)
        return ToolExecResult(ok: ok, output: ok ? "Opened System Settings (\(pane))" : "Could not open System Settings (\(pane))")
    }

    // MARK: - EventKit (Calendar & Reminders)

    /// Verifies that the bundle's `Info.plist` dictionary declares at least one required usage description key
    /// BEFORE calling EventKit / Contacts TCC request APIs, preventing an immediate macOS `SIGABRT` crash
    /// in headless CLI or unbundled test processes.
    public static func hasUsageDescription(
        keys: [String],
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Bool {
        guard let infoDictionary else { return false }
        for key in keys {
            if let value = infoDictionary[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        return false
    }

    /// Returns upcoming calendar events for the next `daysAhead` days (1...30).
    /// Handles denied/restricted/unprompted TCC permission cleanly without crashing or blocking tests.
    public static func calendarEvents(
        daysAhead: Int = 3,
        requestAccessIfNeeded: Bool = false,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) async -> ToolExecResult {
        let status = EKEventStore.authorizationStatus(for: .event)
        var granted = (status == .fullAccess)
        if !granted && status == .notDetermined && requestAccessIfNeeded {
            guard hasUsageDescription(
                keys: ["NSCalendarsFullAccessUsageDescription", "NSCalendarsUsageDescription"],
                infoDictionary: infoDictionary
            ) else {
                return ToolExecResult(
                    ok: false,
                    output: "Calendar access cannot be requested without an app bundle Info.plist usage description (NSCalendarsFullAccessUsageDescription)."
                )
            }
            let store = EKEventStore()
            granted = (try? await store.requestFullAccessToEvents()) ?? false
        }
        guard granted else {
            return ToolExecResult(
                ok: false,
                output: "Calendar access is not granted (status: \(status.rawValue)). Enable Calendar permission for Benson in System Settings > Privacy & Security > Calendars."
            )
        }
        let store = EKEventStore()
        let days = min(max(daysAhead, 1), 30)
        let now = Date()
        let end = Calendar.current.date(byAdding: .day, value: days, to: now) ?? now.addingTimeInterval(Double(days) * 86_400)
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
        guard !events.isEmpty else {
            return ToolExecResult(ok: true, output: "No calendar events in the next \(days) day\(days == 1 ? "" : "s").")
        }
        let df = DateFormatter()
        df.dateFormat = "EEE MMM d, HH:mm"
        let lines = events.prefix(25).map { ev -> String in
            let title = (ev.title ?? "(untitled)").trimmingCharacters(in: .whitespacesAndNewlines)
            let when = ev.isAllDay ? "\(df.string(from: ev.startDate).prefix(10)) (All day)" : "\(df.string(from: ev.startDate))"
            let loc = (ev.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return loc.isEmpty ? "• \(when): \(title)" : "• \(when): \(title) @ \(loc.prefix(50))"
        }
        return ToolExecResult(ok: true, output: "CALENDAR EVENTS (next \(days)d):\n" + lines.joined(separator: "\n"))
    }

    /// Creates a native macOS Reminder via EventKit (with optional ISO-8601 due date).
    public static func createReminder(
        title: String,
        notes: String? = nil,
        dueISO: String? = nil,
        requestAccessIfNeeded: Bool = false,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) async -> ToolExecResult {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            return ToolExecResult(ok: false, output: "Missing reminder title")
        }
        let status = EKEventStore.authorizationStatus(for: .reminder)
        var granted = (status == .fullAccess)
        if !granted && status == .notDetermined && requestAccessIfNeeded {
            guard hasUsageDescription(
                keys: ["NSRemindersFullAccessUsageDescription", "NSRemindersUsageDescription"],
                infoDictionary: infoDictionary
            ) else {
                return ToolExecResult(
                    ok: false,
                    output: "Reminders access cannot be requested without an app bundle Info.plist usage description (NSRemindersFullAccessUsageDescription)."
                )
            }
            let store = EKEventStore()
            granted = (try? await store.requestFullAccessToReminders()) ?? false
        }
        guard granted else {
            return ToolExecResult(
                ok: false,
                output: "Reminders access is not granted (status: \(status.rawValue)). Enable Reminders permission for Benson in System Settings > Privacy & Security > Reminders."
            )
        }
        let store = EKEventStore()
        guard let calendar = store.defaultCalendarForNewReminders() else {
            return ToolExecResult(ok: false, output: "No default Reminders list configured on this Mac.")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.title = cleanTitle
        reminder.calendar = calendar
        if let notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reminder.notes = notes
        }
        if let dueISO, !dueISO.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            let parsed = iso.date(from: dueISO) ?? {
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.dateFormat = "yyyy-MM-dd HH:mm"
                return df.date(from: dueISO)
            }()
            if let dueDate = parsed {
                reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: dueDate)
            }
        }
        do {
            try store.save(reminder, commit: true)
            return ToolExecResult(ok: true, output: "Created reminder \"\(cleanTitle.prefix(80))\"")
        } catch {
            return ToolExecResult(ok: false, output: "Could not save reminder: \(error.localizedDescription)")
        }
    }

    // MARK: - Contacts Lookup

    /// Looks up contacts matching `query` via `CNContactStore`, returning name + email/phone safely.
    public static func findContact(
        query: String,
        requestAccessIfNeeded: Bool = false,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) async -> ToolExecResult {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return ToolExecResult(ok: false, output: "Missing contact query") }
        let status = CNContactStore.authorizationStatus(for: .contacts)
        var granted = (status == .authorized)
        if !granted && status == .notDetermined && requestAccessIfNeeded {
            guard hasUsageDescription(keys: ["NSContactsUsageDescription"], infoDictionary: infoDictionary) else {
                return ToolExecResult(
                    ok: false,
                    output: "Contacts access cannot be requested without an app bundle Info.plist usage description (NSContactsUsageDescription)."
                )
            }
            let store = CNContactStore()
            granted = (try? await store.requestAccess(for: .contacts)) ?? false
        }
        guard granted else {
            return ToolExecResult(
                ok: false,
                output: "Contacts access is not granted (status: \(status.rawValue)). Enable Contacts permission for Benson in System Settings > Privacy & Security > Contacts."
            )
        }
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor
        ]
        do {
            let predicate = CNContact.predicateForContacts(matchingName: q)
            let matches = try store.unifiedContacts(matching: predicate, keysToFetch: keys)
            guard !matches.isEmpty else {
                return ToolExecResult(ok: true, output: "No contacts found matching \"\(q.prefix(60))\".")
            }
            let lines = matches.prefix(10).map { c -> String in
                let full = "\(c.givenName) \(c.familyName)".trimmingCharacters(in: .whitespaces)
                let name = full.isEmpty ? c.organizationName : full
                let emails = c.emailAddresses.prefix(2).map { String($0.value) }.joined(separator: ", ")
                let phones = c.phoneNumbers.prefix(2).map { $0.value.stringValue }.joined(separator: ", ")
                var details: [String] = []
                if !emails.isEmpty { details.append("email: \(emails)") }
                if !phones.isEmpty { details.append("phone: \(phones)") }
                return details.isEmpty ? "• \(name)" : "• \(name) (\(details.joined(separator: "; ")))"
            }
            return ToolExecResult(ok: true, output: "CONTACTS matching \"\(q.prefix(60))\":\n" + lines.joined(separator: "\n"))
        } catch {
            return ToolExecResult(ok: false, output: "Contacts search failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Helper

    private static func runDirectProcess(executable: String, arguments: [String], timeoutSeconds: Double) async -> ToolExecResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                proc.environment = [
                    "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                    "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                    "LANG": "en_US.UTF-8"
                ]
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                let sema = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in sema.signal() }
                do {
                    try proc.run()
                } catch {
                    cont.resume(returning: ToolExecResult(ok: false, output: error.localizedDescription))
                    return
                }
                if sema.wait(timeout: .now() + timeoutSeconds) == .timedOut {
                    proc.terminate()
                    cont.resume(returning: ToolExecResult(ok: false, output: "Timed out after \(Int(timeoutSeconds))s"))
                    return
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let outStr = String(decoding: outData.prefix(6000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let errStr = String(decoding: errData.prefix(2000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let combined = [outStr, errStr.isEmpty ? nil : "stderr: \(errStr)"].compactMap { $0 }.joined(separator: "\n")
                cont.resume(returning: ToolExecResult(ok: proc.terminationStatus == 0, output: combined.isEmpty ? "OK" : combined))
            }
        }
    }
}
