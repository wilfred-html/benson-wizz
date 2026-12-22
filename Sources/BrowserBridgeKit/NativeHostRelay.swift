import Darwin
import Foundation

/// The native messaging host's work: the browser starts it with a pipe on stdin and stdout, and it
/// relays every frame between that pipe and the Benson app's local socket, unchanged. While the app is
/// not running it keeps trying to connect, and it tells the extension whether the app is there.
public final class NativeHostRelay: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var input: Int32
        public var output: Int32
        public var socketPath: String
        /// `chrome-extension://<id>/`, the browser's first argument.
        public var origin: String
        public var browserPID: pid_t
        public var retryInterval: TimeInterval
        public var version: String

        public init(
            input: Int32 = STDIN_FILENO,
            output: Int32 = STDOUT_FILENO,
            socketPath: String = BridgeSocket.defaultPath(),
            origin: String,
            browserPID: pid_t = getppid(),
            retryInterval: TimeInterval = 1.0,
            version: String = "1"
        ) {
            self.input = input
            self.output = output
            self.socketPath = socketPath
            self.origin = origin
            self.browserPID = browserPID
            self.retryInterval = retryInterval
            self.version = version
        }
    }

    public let configuration: Configuration
    private let socketLock = NSLock()
    private let outputLock = NSLock()
    private let stateLock = NSLock()
    private var socketFD: Int32 = -1
    private var stopped = false
    private let log: @Sendable (String) -> Void

    public init(configuration: Configuration, log: @escaping @Sendable (String) -> Void = NativeHostRelay.standardErrorLog) {
        self.configuration = configuration
        self.log = log
    }

    public static let standardErrorLog: @Sendable (String) -> Void = { line in
        FileHandle.standardError.write(Data("benson-browser-host: \(line)\n".utf8))
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    /// Relays until the browser closes the pipe. Returns the exit status.
    public func run() -> Int32 {
        let connector = Thread { [self] in self.connectLoop() }
        connector.name = "benson-host-connector"
        connector.start()
        readBrowserLoop()
        stop()
        return 0
    }

    public func stop() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
        socketLock.lock()
        if socketFD >= 0 { shutdown(socketFD, SHUT_RDWR) }
        socketLock.unlock()
    }

    // MARK: Browser to app

    private func readBrowserLoop() {
        while !isStopped {
            let frame: Data?
            do {
                frame = try FramedIO.readFrame(fd: configuration.input, maxBytes: NativeMessageFraming.maxFromBrowser)
            } catch {
                log("reading from the browser failed: \(error)")
                return
            }
            guard let frame else { return }
            forwardToApp(frame)
        }
    }

    private func forwardToApp(_ frame: Data) {
        socketLock.lock()
        defer { socketLock.unlock() }
        guard socketFD >= 0 else {
            log("Benson is not running; a message from the browser was dropped")
            return
        }
        do {
            try FramedIO.writeFrame(fd: socketFD, frame, maxBytes: NativeMessageFraming.maxFromBrowser)
        } catch {
            log("writing to Benson failed: \(error)")
            shutdown(socketFD, SHUT_RDWR)
        }
    }

    // MARK: App to browser

    private func sendToBrowser(_ payload: Data) {
        outputLock.lock()
        defer { outputLock.unlock() }
        do {
            try FramedIO.writeFrame(fd: configuration.output, payload, maxBytes: NativeMessageFraming.maxToBrowser)
        } catch NativeMessageFraming.FramingError.tooLarge(let size) {
            log("dropped a \(size)-byte message: the browser takes at most 1 MB")
        } catch {
            log("writing to the browser failed: \(error)")
        }
    }

    private func sendStatus(connected: Bool) {
        if let data = try? JSONEncoder().encode(BridgeEvent(event: "benson", data: BensonStatus(connected: connected))) {
            sendToBrowser(data)
        }
    }

    private func connectLoop() {
        var announcedDisconnected = false
        while !isStopped {
            guard let fd = BridgeSocket.connect(to: configuration.socketPath) else {
                if !announcedDisconnected {
                    sendStatus(connected: false)
                    announcedDisconnected = true
                }
                Thread.sleep(forTimeInterval: configuration.retryInterval)
                continue
            }
            let hello = HostHello(
                name: BrowserBridgeProtocol.hostExecutableName,
                version: configuration.version,
                origin: configuration.origin,
                browserPID: configuration.browserPID,
                pid: getpid()
            )
            guard let helloData = try? JSONEncoder().encode(BridgeEvent(event: "host", data: hello)),
                  (try? FramedIO.writeFrame(fd: fd, helloData, maxBytes: NativeMessageFraming.maxToBrowser)) != nil else {
                close(fd)
                Thread.sleep(forTimeInterval: configuration.retryInterval)
                continue
            }
            socketLock.lock()
            socketFD = fd
            socketLock.unlock()
            sendStatus(connected: true)
            announcedDisconnected = false

            while !isStopped {
                let frame: Data?
                do {
                    frame = try FramedIO.readFrame(fd: fd, maxBytes: NativeMessageFraming.maxToBrowser)
                } catch {
                    log("reading from Benson failed: \(error)")
                    break
                }
                guard let frame else { break }
                sendToBrowser(frame)
            }

            socketLock.lock()
            socketFD = -1
            close(fd)
            socketLock.unlock()
            if !isStopped {
                sendStatus(connected: false)
                announcedDisconnected = true
                Thread.sleep(forTimeInterval: configuration.retryInterval)
            }
        }
    }
}
