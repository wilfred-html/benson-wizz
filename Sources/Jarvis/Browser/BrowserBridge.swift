import AppKit
import BrowserBridgeKit
import Combine
import Foundation

/// Benson's end of the browser extension: a user-private Unix socket (BridgeSocket) that the native
/// messaging host connects to. Each browser profile with the extension is one connection.
public final class BrowserBridge: @unchecked Sendable {
    public static let shared = BrowserBridge()

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var socketPath = ""
    private var connections: [Int: BrowserConnection] = [:]
    private var nextConnectionID = 1

    init() {}

    /// Starts listening (idempotent) and, inside Benson.app, installs the host manifest for each browser.
    public func start(socketPath path: String = BridgeSocket.defaultPath(), installHostManifests: Bool = true) {
        if installHostManifests, let host = NativeHostInstaller.bundledHostPath() {
            let installed = NativeHostInstaller.install(hostPath: host)
            if !installed.isEmpty {
                Task { @MainActor in
                    AppState.shared.appendLog("Browser extension: ready for \(installed.joined(separator: ", "))")
                }
            }
        }
        lock.lock()
        guard listenFD < 0 else {
            lock.unlock()
            return
        }
        let fd: Int32
        do {
            fd = try BridgeSocket.listen(at: path)
        } catch {
            lock.unlock()
            let reason = String(describing: error)
            Task { @MainActor in
                AppState.shared.appendLog("Browser extension: could not open the local socket (\(reason))")
            }
            return
        }
        listenFD = fd
        socketPath = path
        lock.unlock()

        let accepter = Thread { [weak self] in self?.acceptLoop(fd) }
        accepter.name = "benson-browser-bridge"
        accepter.start()
    }

    /// Stops listening, closes every connection and removes the socket file.
    public func stop() {
        lock.lock()
        let fd = listenFD
        let path = socketPath
        let open = Array(connections.values)
        listenFD = -1
        connections.removeAll()
        lock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
            unlink(path)
        }
        for connection in open { connection.close() }
        publishStatus()
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            admit(client)
        }
    }

    /// Accepts a host connection only from the same user. The browser is the host's parent process, read
    /// from the kernel rather than taken from the host's own word.
    private func admit(_ fd: Int32) {
        guard let uid = BridgeSocket.peerUID(fd), uid == getuid() else {
            close(fd)
            return
        }
        BridgeSocket.setNoSigPipe(fd)
        let hostPID = BridgeSocket.peerPID(fd) ?? 0
        let browserPID = hostPID > 0 ? (BridgeSocket.parentPID(of: hostPID) ?? 0) : 0
        let app = browserPID > 0 ? NSRunningApplication(processIdentifier: browserPID) : nil
        lock.lock()
        let id = nextConnectionID
        nextConnectionID += 1
        let connection = BrowserConnection(
            id: id,
            fd: fd,
            browserPID: browserPID,
            browserBundleID: app?.bundleIdentifier ?? "",
            browserAppName: app?.localizedName ?? ""
        )
        connections[id] = connection
        lock.unlock()
        connection.onStateChange = { [weak self] conn in
            guard let self else { return }
            if conn.isClosed {
                self.lock.withLock { _ = self.connections.removeValue(forKey: conn.id) }
            }
            self.publishStatus()
        }
        connection.start()
    }

    private func publishStatus() {
        let names = readyConnections().map(\.displayName)
        var unique: [String] = []
        for name in names where !unique.contains(name) { unique.append(name) }
        Task { @MainActor in BrowserExtensionStatus.shared.update(unique) }
    }

    /// Connections whose extension answered `hello`.
    public func readyConnections() -> [BrowserConnection] {
        lock.withLock { connections.values.filter { $0.isReady } }.sorted { $0.id < $1.id }
    }

    /// Ready connections from the browser process `pid` (one per profile).
    public func connections(forBrowserPID pid: pid_t) -> [BrowserConnection] {
        guard pid > 0 else { return [] }
        return readyConnections().filter { $0.browserPID == pid }
    }

    public func hasConnection(forBrowserPID pid: pid_t) -> Bool {
        !connections(forBrowserPID: pid).isEmpty
    }

    /// Sends `hello` again on every connection, so the extension has the current list of sites to refuse
    /// (after the user edits the Hidden apps and sites list).
    public func resendSensitiveHosts() {
        for connection in readyConnections() {
            connection.sendHello(isUpdate: true)
        }
    }
}

/// One host connection: requests out, answers back by id.
public final class BrowserConnection: @unchecked Sendable {
    public let id: Int
    public let browserPID: pid_t
    public let browserBundleID: String
    public let browserAppName: String
    private let fd: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var pending: [Int: @Sendable (Result<Data, BrowserBridgeError>) -> Void] = [:]
    private var nextRequestID = 1
    private var closed = false
    private var host: HostHello?
    private var helloResult: HelloResult?
    var onStateChange: (@Sendable (BrowserConnection) -> Void)?

    /// Every request carries a timeout; this caps the ones that pass a larger value.
    static let maxTimeout: TimeInterval = 20

    init(id: Int, fd: Int32, browserPID: pid_t, browserBundleID: String, browserAppName: String) {
        self.id = id
        self.fd = fd
        self.browserPID = browserPID
        self.browserBundleID = browserBundleID
        self.browserAppName = browserAppName
    }

    public var isClosed: Bool { stateLock.withLock { closed } }
    public var isReady: Bool { stateLock.withLock { !closed && helloResult != nil } }
    public var hello: HelloResult? { stateLock.withLock { helloResult } }
    public var hostHello: HostHello? { stateLock.withLock { host } }

    public var displayName: String {
        if !browserAppName.isEmpty { return browserAppName }
        return hello?.browser.name ?? "Browser"
    }

    func start() {
        let reader = Thread { [self] in self.readLoop() }
        reader.name = "benson-browser-connection-\(id)"
        reader.start()
    }

    public func close() {
        let waiting: [@Sendable (Result<Data, BrowserBridgeError>) -> Void] = stateLock.withLock {
            guard !closed else { return [] }
            closed = true
            let all = Array(pending.values)
            pending.removeAll()
            return all
        }
        shutdown(fd, SHUT_RDWR)
        for callback in waiting {
            callback(.failure(BrowserBridgeError(.notConnected, "The browser extension disconnected.")))
        }
    }

    private func readLoop() {
        defer {
            close()
            Darwin.close(fd)
            onStateChange?(self)
        }
        while !isClosed {
            guard let frame = try? FramedIO.readFrame(fd: fd, maxBytes: NativeMessageFraming.maxFromBrowser) else { return }
            route(frame)
        }
    }

    private func route(_ frame: Data) {
        guard let header = try? JSONDecoder().decode(BridgeHeader.self, from: frame) else { return }
        if header.event == "host" {
            guard let event = try? JSONDecoder().decode(BridgeEvent<HostHello>.self, from: frame),
                  BrowserBridgeProtocol.isAllowedOrigin(event.data.origin) else {
                close()
                return
            }
            stateLock.withLock { host = event.data }
            sendHello()
            return
        }
        guard let id = header.id, header.ok != nil else { return }
        let callback = stateLock.withLock { pending.removeValue(forKey: id) }
        callback?(.success(frame))
    }

    /// `hello` carries the sites the extension must refuse: the shared list plus the user's hidden sites. An update
    /// (the user changed the list) that goes unanswered leaves the connection as it was.
    func sendHello(isUpdate: Bool = false) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let params = HelloParams(app: "Benson", appVersion: version, sensitiveHosts: SensitiveSiteGuard.shared.extensionHosts)
        send(.hello, params, timeout: 10) { [weak self] result in
            guard let self else { return }
            guard case .success(let data) = result,
                  let response = try? JSONDecoder().decode(BridgeResponse<HelloResult>.self, from: data),
                  let hello = try? response.unwrap(),
                  hello.protocol == BrowserBridgeProtocol.version else {
                if !isUpdate { self.close() }
                return
            }
            self.stateLock.withLock { self.helloResult = hello }
            self.onStateChange?(self)
        }
    }

    /// Sends a request; `completion` gets the raw answer frame, or an error (including the timeout).
    func send<Params: Encodable>(
        _ method: BridgeMethod,
        _ params: Params,
        timeout: TimeInterval,
        completion: @escaping @Sendable (Result<Data, BrowserBridgeError>) -> Void
    ) {
        let requestID: Int? = stateLock.withLock {
            guard !closed else { return nil }
            let id = nextRequestID
            nextRequestID += 1
            pending[id] = completion
            return id
        }
        guard let requestID else {
            completion(.failure(BrowserBridgeError(.notConnected, "The browser extension is not connected.")))
            return
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(BridgeRequest(id: requestID, method: method, params: params))
        } catch {
            finish(requestID, .failure(BrowserBridgeError(.badRequest, "Could not encode the request.")))
            return
        }
        // The browser refuses anything above 1 MB from the host.
        guard data.count <= NativeMessageFraming.maxToBrowser else {
            finish(requestID, .failure(BrowserBridgeError(.badRequest, "The request is too large for the browser.")))
            return
        }
        let wrote: Bool = writeLock.withLock {
            (try? FramedIO.writeFrame(fd: fd, data, maxBytes: NativeMessageFraming.maxToBrowser)) != nil
        }
        guard wrote else {
            finish(requestID, .failure(BrowserBridgeError(.notConnected, "The browser extension disconnected.")))
            close()
            return
        }
        let wait = min(max(timeout, 0.05), Self.maxTimeout)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.finish(requestID, .failure(BrowserBridgeError(.timeout, "The browser did not answer in time.")))
        }
    }

    private func finish(_ requestID: Int, _ result: Result<Data, BrowserBridgeError>) {
        let callback = stateLock.withLock { pending.removeValue(forKey: requestID) }
        callback?(result)
    }

    static func decode<Result: Decodable>(_ result: Swift.Result<Data, BrowserBridgeError>, as type: Result.Type) throws -> Result {
        switch result {
        case .failure(let error):
            throw error
        case .success(let data):
            let response: BridgeResponse<Result>
            do {
                response = try JSONDecoder().decode(BridgeResponse<Result>.self, from: data)
            } catch {
                // An error answer has no result to decode: read just the error.
                if let failed = try? JSONDecoder().decode(BridgeResponse<EmptyParams>.self, from: data), let info = failed.error {
                    throw BrowserBridgeError(info)
                }
                throw BrowserBridgeError(.invalidResponse, "The browser's answer could not be read.")
            }
            return try response.unwrap()
        }
    }

    /// Awaits the answer to one request.
    public func request<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: BridgeMethod,
        _ params: Params,
        as type: Result.Type,
        timeout: TimeInterval
    ) async throws -> Result {
        let raw: Swift.Result<Data, BrowserBridgeError> = await withCheckedContinuation { continuation in
            send(method, params, timeout: timeout) { result in
                continuation.resume(returning: result)
            }
        }
        return try Self.decode(raw, as: type)
    }

    /// Blocks the calling thread until the answer arrives or the timeout passes. For callers that are
    /// already synchronous and off the main thread (the accessibility snapshot and actions). Never call it
    /// from this connection's reader thread.
    public func requestSync<Params: Encodable, Result: Decodable>(
        _ method: BridgeMethod,
        _ params: Params,
        as type: Result.Type,
        timeout: TimeInterval
    ) throws -> Result {
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        send(method, params, timeout: timeout) { result in
            box.set(result)
            done.signal()
        }
        done.wait()
        return try Self.decode(box.get() ?? .failure(BrowserBridgeError(.timeout, "No answer.")), as: type)
    }

    /// Starts a request and returns a handle to collect its answer later (requests in parallel).
    func begin<Params: Encodable>(_ method: BridgeMethod, _ params: Params, timeout: TimeInterval) -> PendingRequest {
        let pendingRequest = PendingRequest()
        send(method, params, timeout: timeout) { result in
            pendingRequest.complete(result)
        }
        return pendingRequest
    }

    /// The answer of a request started with `begin`.
    final class PendingRequest: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var result: Swift.Result<Data, BrowserBridgeError>?

        fileprivate func complete(_ value: Swift.Result<Data, BrowserBridgeError>) {
            lock.withLock { if result == nil { result = value } }
            done.signal()
        }

        /// Waits until `deadline` (an uptime in seconds) at the latest.
        func wait<Result: Decodable>(until deadline: TimeInterval, as type: Result.Type) throws -> Result {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if lock.withLock({ result == nil }) {
                if remaining <= 0 || done.wait(timeout: .now() + remaining) == .timedOut {
                    throw BrowserBridgeError(.timeout, "The page took too long to answer.")
                }
            }
            let value = lock.withLock { result } ?? .failure(BrowserBridgeError(.timeout, "No answer."))
            return try BrowserConnection.decode(value, as: type)
        }
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Swift.Result<Data, BrowserBridgeError>?
        func set(_ v: Swift.Result<Data, BrowserBridgeError>) { lock.withLock { if value == nil { value = v } } }
        func get() -> Swift.Result<Data, BrowserBridgeError>? { lock.withLock { value } }
    }
}

/// The extension's connection state for the Settings row.
@MainActor
public final class BrowserExtensionStatus: ObservableObject {
    public static let shared = BrowserExtensionStatus()

    /// Browsers whose Benson extension is connected right now (for example "Brave Browser").
    @Published public private(set) var connectedBrowsers: [String] = []

    func update(_ browsers: [String]) {
        guard connectedBrowsers != browsers else { return }
        let added = browsers.filter { !connectedBrowsers.contains($0) }
        let removed = connectedBrowsers.filter { !browsers.contains($0) }
        connectedBrowsers = browsers
        if !added.isEmpty {
            AppState.shared.appendLog("Browser extension: connected in \(added.joined(separator: ", "))")
        }
        if !removed.isEmpty {
            AppState.shared.appendLog("Browser extension: disconnected from \(removed.joined(separator: ", "))")
        }
    }
}

public enum BrowserExtensionLinks {
    /// Where "Get the Extension" leads: the install steps, until the Chrome Web Store listing is live.
    public static let getExtension = URL(string: "https://github.com/kenveroworks/benson/tree/main/browser-extension#install")!
}
