import CoreGraphics
import Foundation

/// The Benson browser protocol, version 1 (browser-extension/PROTOCOL.md). JSON messages in Chrome's
/// native messaging framing; the host relays them between the extension and the app unchanged.
public enum BrowserBridgeProtocol {
    public static let version = 1
    /// Native messaging host name, also in the extension's `connectNative` call.
    public static let hostName = "com.kenveroworks.benson.browser"
    /// The host binary inside Benson.app/Contents/Helpers.
    public static let hostExecutableName = "benson-browser-host"
    /// The unpacked development build, fixed by the `key` in browser-extension/extension/manifest.json.
    public static let developmentExtensionID = "iaidgpmlahidnbkdeekadogebggpoofd"
    /// Chrome Web Store builds. The store assigns the id at the first upload; add it here
    /// (browser-extension/README.md, "Chrome Web Store").
    public static let storeExtensionIDs: [String] = []

    public static var allowedExtensionIDs: [String] { [developmentExtensionID] + storeExtensionIDs }

    /// `allowed_origins` for the host manifest: only Benson's own extension ids.
    public static var allowedOrigins: [String] { allowedExtensionIDs.map { "chrome-extension://\($0)/" } }

    /// The extension id in a `chrome-extension://<id>/` origin (32 letters a to p), or nil.
    public static func extensionID(fromOrigin origin: String) -> String? {
        let prefix = "chrome-extension://"
        guard origin.hasPrefix(prefix) else { return nil }
        var rest = origin.dropFirst(prefix.count)
        if rest.hasSuffix("/") { rest = rest.dropLast() }
        let id = String(rest)
        guard id.count == 32, id.allSatisfy({ ("a"..."p").contains($0) }) else { return nil }
        return id
    }

    public static func isAllowedOrigin(_ origin: String) -> Bool {
        guard let id = extensionID(fromOrigin: origin) else { return false }
        return allowedExtensionIDs.contains(id)
    }
}

public enum BridgeMethod: String, Codable, Sendable, CaseIterable {
    case hello, state, snapshot, click, type, select, scroll, focus, inspect
    case navigate, openTab, readText, waitSettled
}

/// Error codes. Unknown codes from a newer extension decode as `.unknown`.
public enum BridgeErrorCode: String, Sendable, CaseIterable {
    case badRequest = "bad_request"
    case unknownMethod = "unknown_method"
    case noTab = "no_tab"
    case restrictedPage = "restricted_page"
    case sensitiveSite = "sensitive_site"
    case incognito
    case staleElement = "stale_element"
    case notVisible = "not_visible"
    case disabled
    case passwordField = "password_field"
    case notEditable = "not_editable"
    case notFound = "not_found"
    case unsupported
    case navigated
    case timeout
    case `internal`
    // Raised by the app, never sent by the extension.
    case notConnected = "not_connected"
    case invalidResponse = "invalid_response"
    case unknown

    /// The app's own path (accessibility, a real click) can still do what the extension could not.
    /// False when the page refused for a reason the app should report instead (the control is disabled,
    /// covered, a password field, a bank or password manager site, which the app hides like a hidden app) or
    /// when the page changed under the request.
    public var allowsFallback: Bool {
        switch self {
        case .notConnected, .timeout, .internal, .invalidResponse, .unsupported, .restrictedPage,
             .incognito, .noTab, .unknownMethod, .badRequest, .unknown:
            return true
        case .staleElement, .notVisible, .disabled, .passwordField, .notEditable, .notFound, .navigated, .sensitiveSite:
            return false
        }
    }
}

public struct BridgeErrorInfo: Codable, Sendable, Equatable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var knownCode: BridgeErrorCode { BridgeErrorCode(rawValue: code) ?? .unknown }
}

/// What a request failed with, on the app side.
public struct BrowserBridgeError: Error, Sendable, Equatable, CustomStringConvertible {
    public let code: BridgeErrorCode
    public let message: String

    public init(_ code: BridgeErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }

    public init(_ info: BridgeErrorInfo) {
        self.code = info.knownCode
        self.message = info.message
    }

    public var description: String { "\(code.rawValue): \(message)" }
}

// MARK: - Envelope

public struct BridgeRequest<Params: Encodable>: Encodable {
    public let v: Int
    public let id: Int
    public let method: String
    public let params: Params

    public init(id: Int, method: BridgeMethod, params: Params) {
        self.v = BrowserBridgeProtocol.version
        self.id = id
        self.method = method.rawValue
        self.params = params
    }
}

/// Just enough of any message to route it.
public struct BridgeHeader: Decodable, Sendable {
    public let v: Int?
    public let id: Int?
    public let ok: Bool?
    public let event: String?
    public let method: String?
}

public struct BridgeResponse<Result: Decodable>: Decodable {
    public let id: Int
    public let ok: Bool
    public let result: Result?
    public let error: BridgeErrorInfo?

    /// The result, or the error the extension answered with.
    public func unwrap() throws -> Result {
        if ok, let result { return result }
        if let error { throw BrowserBridgeError(error) }
        throw BrowserBridgeError(.invalidResponse, "The answer had no result.")
    }
}

public struct BridgeEvent<Payload: Codable>: Codable {
    public let v: Int
    public let event: String
    public let data: Payload

    public init(event: String, data: Payload) {
        self.v = BrowserBridgeProtocol.version
        self.event = event
        self.data = data
    }
}

/// First message from the host to the app on each connection (`event: "host"`).
public struct HostHello: Codable, Sendable, Equatable {
    public let name: String
    public let version: String
    /// `chrome-extension://<id>/`, as the browser passed it to the host.
    public let origin: String
    /// The process that started the host: the browser.
    public let browserPID: Int32
    public let pid: Int32

    public init(name: String, version: String, origin: String, browserPID: Int32, pid: Int32) {
        self.name = name
        self.version = version
        self.origin = origin
        self.browserPID = browserPID
        self.pid = pid
    }
}

/// Host to extension (`event: "benson"`): whether the app is on the other end.
public struct BensonStatus: Codable, Sendable, Equatable {
    public let connected: Bool

    public init(connected: Bool) {
        self.connected = connected
    }
}

public struct EmptyParams: Codable, Sendable {
    public init() {}
}

// MARK: - Methods

public struct HelloParams: Encodable, Sendable {
    public let app: String
    public let appVersion: String
    public let `protocol`: Int
    public let sensitiveHosts: [String]?

    public init(app: String, appVersion: String, sensitiveHosts: [String]? = nil) {
        self.app = app
        self.appVersion = appVersion
        self.protocol = BrowserBridgeProtocol.version
        self.sensitiveHosts = sensitiveHosts
    }
}

public struct HelloResult: Decodable, Sendable, Equatable {
    public struct ExtensionInfo: Decodable, Sendable, Equatable {
        public let id: String
        public let version: String
    }

    public struct BrowserInfo: Decodable, Sendable, Equatable {
        public let name: String
        public let userAgent: String?
    }

    public let `protocol`: Int
    public let `extension`: ExtensionInfo
    public let browser: BrowserInfo
    public let incognitoAllowed: Bool?
    public let methods: [String]?
}

public struct TabInfo: Codable, Sendable, Equatable {
    public let id: Int
    public let windowId: Int
    public let index: Int?
    public let url: String
    public let title: String
    public let status: String?
    public let incognito: Bool?
}

public struct WindowInfo: Codable, Sendable, Equatable {
    public let id: Int
    public let focused: Bool
    public let state: String?
    public let left: Double?
    public let top: Double?
    public let width: Double?
    public let height: Double?
    public let type: String?

    /// The window's frame in screen points (top-left origin), when the browser reported it.
    public var frame: CGRect? {
        guard let left, let top, let width, let height, width > 0, height > 0 else { return nil }
        return CGRect(x: left, y: top, width: width, height: height)
    }
}

public struct TabParams: Encodable, Sendable {
    public let tabId: Int?

    public init(tabId: Int? = nil) {
        self.tabId = tabId
    }
}

public struct StateResult: Decodable, Sendable {
    public let tab: TabInfo
    public let window: WindowInfo
    /// "ok", or the error code a page request would get ("sensitive_site", ...).
    public let page: String
}

public struct SnapshotParams: Encodable, Sendable {
    public let tabId: Int?
    public let maxElements: Int

    public init(tabId: Int? = nil, maxElements: Int) {
        self.tabId = tabId
        self.maxElements = maxElements
    }
}

public struct PageViewport: Codable, Sendable, Equatable {
    public let width: Double
    public let height: Double
    public let clientWidth: Double?
    public let clientHeight: Double?
    public let scrollX: Double?
    public let scrollY: Double?
    public let dpr: Double?
    public let vvScale: Double?
    public let vvLeft: Double?
    public let vvTop: Double?
    public let screenX: Double?
    public let screenY: Double?
    public let outerWidth: Double?
    public let outerHeight: Double?

    public init(
        width: Double, height: Double, clientWidth: Double? = nil, clientHeight: Double? = nil,
        scrollX: Double? = nil, scrollY: Double? = nil, dpr: Double? = nil, vvScale: Double? = nil,
        vvLeft: Double? = nil, vvTop: Double? = nil, screenX: Double? = nil, screenY: Double? = nil,
        outerWidth: Double? = nil, outerHeight: Double? = nil
    ) {
        self.width = width
        self.height = height
        self.clientWidth = clientWidth
        self.clientHeight = clientHeight
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.dpr = dpr
        self.vvScale = vvScale
        self.vvLeft = vvLeft
        self.vvTop = vvTop
        self.screenX = screenX
        self.screenY = screenY
        self.outerWidth = outerWidth
        self.outerHeight = outerHeight
    }
}

/// One visible control. `rect` is `[x, y, width, height]` in CSS pixels of the top-level viewport.
public struct PageElement: Codable, Sendable, Equatable {
    public let id: String
    public let role: String
    public let name: String
    public let rect: [Double]
    public let point: [Double]?
    public let value: String?
    public let disabled: Bool?
    public let expanded: Bool?
    public let selected: Bool?
    public let focused: Bool?
    public let multiline: Bool?
    public let options: [String]?
    /// Found by its pointer cursor or click handler rather than by its tag or role.
    public let generic: Bool?
    /// Optional row/card/fieldset label attached when duplicate button labels share the same name.
    public let context: String?

    public init(
        id: String, role: String, name: String, rect: [Double], point: [Double]? = nil, value: String? = nil,
        disabled: Bool? = nil, expanded: Bool? = nil, selected: Bool? = nil, focused: Bool? = nil,
        multiline: Bool? = nil, options: [String]? = nil, generic: Bool? = nil, context: String? = nil
    ) {
        self.id = id
        self.role = role
        self.name = name
        self.rect = rect
        self.point = point
        self.value = value
        self.disabled = disabled
        self.expanded = expanded
        self.selected = selected
        self.focused = focused
        self.multiline = multiline
        self.options = options
        self.generic = generic
        self.context = context
    }

    public var cssRect: CGRect? { BridgeGeometry.rect(rect) }
}

/// Optional WebMCP tool discovered on the page via `navigator.modelContext` or declarative markup.
public struct WebMCPTool: Codable, Sendable, Equatable {
    public let name: String
    public let description: String?
    public let source: String?

    public init(name: String, description: String? = nil, source: String? = nil) {
        self.name = name
        self.description = description
        self.source = source
    }
}

public struct PageSnapshot: Decodable, Sendable {
    public let tab: TabInfo
    public let window: WindowInfo
    /// Page zoom (1 is 100%).
    public let zoom: Double?
    /// Changes whenever the page is replaced; element ids are only valid with it.
    public let docId: String
    public let url: String
    public let title: String
    public let readyState: String?
    public let viewport: PageViewport
    public let elements: [PageElement]
    /// Password fields, to mask in screenshots. Never their contents.
    public let secureRects: [[Double]]
    /// Visible frames from other sites, whose controls are not listed.
    public let opaqueFrames: [[Double]]?
    /// Optional WebMCP tools exposed by the page.
    public let webmcpTools: [WebMCPTool]?
    public let truncated: Bool?
    public let visited: Int?
    public let ms: Double?
}

/// Parameters for every request about one element.
public struct ElementParams: Encodable, Sendable {
    public let tabId: Int
    public let id: String
    public let docId: String
    public var count: Int?
    public var button: String?
    public var text: String?
    public var replace: Bool?
    public var option: String?
    public var dx: Double?
    public var dy: Double?

    public init(tabId: Int, id: String, docId: String) {
        self.tabId = tabId
        self.id = id
        self.docId = docId
    }
}

/// Scrolls whatever is under a point (top-level CSS px), or the page.
public struct ScrollParams: Encodable, Sendable {
    public let tabId: Int?
    public let x: Double?
    public let y: Double?
    public let dx: Double
    public let dy: Double

    public init(tabId: Int? = nil, x: Double? = nil, y: Double? = nil, dx: Double, dy: Double) {
        self.tabId = tabId
        self.x = x
        self.y = y
        self.dx = dx
        self.dy = dy
    }
}

public struct ActionResult: Decodable, Sendable, Equatable {
    public let point: [Double]?
    public let value: String?
    public let openURL: String?
    public let openedTabId: Int?
    public let length: Int?
    public let matches: Bool?
    public let selected: String?
    public let focused: Bool?
    public let moved: Bool?
    public let unchanged: Bool?
    /// True when a synthetic click produced observable DOM, URL, focus, or control-state mutation.
    public let mutated: Bool?
}

public struct InspectResult: Decodable, Sendable, Equatable {
    public let role: String?
    public let value: String?
    public let disabled: Bool?
    public let expanded: Bool?
    public let selected: Bool?
    public let focused: Bool?
    public let secret: Bool?
}

public struct ReadTextParams: Encodable, Sendable {
    public let tabId: Int?
    public let maxChars: Int

    public init(tabId: Int? = nil, maxChars: Int) {
        self.tabId = tabId
        self.maxChars = maxChars
    }
}

public struct TextResult: Decodable, Sendable, Equatable {
    public let text: String
    public let truncated: Bool
    public let title: String?
    public let url: String?
}

public struct WaitSettledParams: Encodable, Sendable {
    public let tabId: Int?
    public let timeoutMs: Int
    public let quietMs: Int

    public init(tabId: Int? = nil, timeoutMs: Int, quietMs: Int = 300) {
        self.tabId = tabId
        self.timeoutMs = timeoutMs
        self.quietMs = quietMs
    }
}

public struct SettleResult: Decodable, Sendable, Equatable {
    /// Loaded, and quiet or still changing after the busy limit.
    public let settled: Bool
    /// No new page structure for the quiet window (false: it kept changing).
    public let quiet: Bool?
    public let readyState: String?
    public let waitedMs: Int?
    public let tabId: Int?
}

public struct NavigateParams: Encodable, Sendable {
    public let tabId: Int?
    public let url: String

    public init(tabId: Int? = nil, url: String) {
        self.tabId = tabId
        self.url = url
    }
}

public struct OpenTabParams: Encodable, Sendable {
    public let url: String
    public let active: Bool
    public let reuseHost: Bool
    public let keepPathIfRoot: Bool
    public let focusWindow: Bool

    public init(url: String, active: Bool = true, reuseHost: Bool, keepPathIfRoot: Bool = true, focusWindow: Bool = true) {
        self.url = url
        self.active = active
        self.reuseHost = reuseHost
        self.keepPathIfRoot = keepPathIfRoot
        self.focusWindow = focusWindow
    }
}

public struct OpenTabResult: Decodable, Sendable, Equatable {
    public let tabId: Int
    public let reused: Bool?
    public let navigated: Bool?
}

public enum BridgeGeometry {
    /// `[x, y, width, height]` as a rect, or nil when malformed.
    public static func rect(_ values: [Double]) -> CGRect? {
        guard values.count == 4, values.allSatisfy({ $0.isFinite }), values[2] >= 0, values[3] >= 0 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }
}
