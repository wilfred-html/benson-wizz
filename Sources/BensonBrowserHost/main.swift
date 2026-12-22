import BrowserBridgeKit
import Darwin
import Foundation

// Benson's native messaging host. The browser starts it when the Benson extension connects, passing the
// extension's origin as the first argument; it relays messages to the Benson app (NativeHostRelay).

signal(SIGPIPE, SIG_IGN)

let origin = CommandLine.arguments.dropFirst().first { $0.hasPrefix("chrome-extension://") } ?? ""
guard BrowserBridgeProtocol.isAllowedOrigin(origin) else {
    let caller = origin.isEmpty ? "a caller that is not the Benson extension" : origin
    FileHandle.standardError.write(Data("benson-browser-host: not starting for \(caller)\n".utf8))
    exit(2)
}

let relay = NativeHostRelay(configuration: NativeHostRelay.Configuration(origin: origin))
exit(relay.run())
