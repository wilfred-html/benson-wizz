import BrowserBridgeKit
import Foundation

/// Registers Benson's native messaging host with each Chromium browser the user has. A browser looks for
/// host manifests in `NativeMessagingHosts` inside its user data folder; Benson writes one there only for
/// browsers whose folder already exists, and only names Benson's own extension ids as allowed callers.
public enum NativeHostInstaller {
    public struct Browser: Sendable, Equatable {
        public let name: String
        /// User data folder, relative to ~/Library/Application Support.
        public let userDataFolder: String
    }

    public static let browsers: [Browser] = [
        Browser(name: "Google Chrome", userDataFolder: "Google/Chrome"),
        Browser(name: "Google Chrome Beta", userDataFolder: "Google/Chrome Beta"),
        Browser(name: "Google Chrome Dev", userDataFolder: "Google/Chrome Dev"),
        Browser(name: "Google Chrome Canary", userDataFolder: "Google/Chrome Canary"),
        Browser(name: "Chromium", userDataFolder: "Chromium"),
        Browser(name: "Brave", userDataFolder: "BraveSoftware/Brave-Browser"),
        Browser(name: "Brave Beta", userDataFolder: "BraveSoftware/Brave-Browser-Beta"),
        Browser(name: "Brave Nightly", userDataFolder: "BraveSoftware/Brave-Browser-Nightly"),
        Browser(name: "Microsoft Edge", userDataFolder: "Microsoft Edge"),
        Browser(name: "Microsoft Edge Beta", userDataFolder: "Microsoft Edge Beta"),
        Browser(name: "Microsoft Edge Dev", userDataFolder: "Microsoft Edge Dev"),
        Browser(name: "Microsoft Edge Canary", userDataFolder: "Microsoft Edge Canary"),
        Browser(name: "Vivaldi", userDataFolder: "Vivaldi"),
        Browser(name: "Arc", userDataFolder: "Arc/User Data")
    ]

    public static var manifestFileName: String { "\(BrowserBridgeProtocol.hostName).json" }

    /// The host manifest pointing at `hostPath`.
    public static func manifestData(hostPath: String) -> Data {
        let manifest: [String: Any] = [
            "name": BrowserBridgeProtocol.hostName,
            "description": "Benson browser bridge",
            "path": hostPath,
            "type": "stdio",
            "allowed_origins": BrowserBridgeProtocol.allowedOrigins
        ]
        let data = (try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return data + Data("\n".utf8)
    }

    /// The host inside the running Benson.app, or nil when Benson runs outside an app bundle (tests, `swift run`).
    public static func bundledHostPath(bundle: Bundle = .main) -> String? {
        let url = bundle.bundleURL
        guard url.pathExtension == "app" else { return nil }
        let host = url.appendingPathComponent("Contents/Helpers/\(BrowserBridgeProtocol.hostExecutableName)").path
        return FileManager.default.isExecutableFile(atPath: host) ? host : nil
    }

    /// Writes the manifest for every browser whose user data folder exists. Returns the browsers that now
    /// point at `hostPath` and did not before.
    @discardableResult
    public static func install(hostPath: String, applicationSupport: URL? = nil) -> [String] {
        let fm = FileManager.default
        guard let base = applicationSupport
                ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return [] }
        let data = manifestData(hostPath: hostPath)
        var changed: [String] = []
        for browser in browsers {
            let userData = base.appendingPathComponent(browser.userDataFolder, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: userData.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let folder = userData.appendingPathComponent("NativeMessagingHosts", isDirectory: true)
            let file = folder.appendingPathComponent(manifestFileName)
            if (try? Data(contentsOf: file)) == data { continue }
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                changed.append(browser.name)
            } catch {
                continue
            }
        }
        return changed
    }
}
