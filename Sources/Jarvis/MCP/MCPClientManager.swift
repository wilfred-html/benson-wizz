import Foundation

/// Configuration for a single local stdio MCP server loaded from `mcp-servers.json`.
public struct MCPServerConfig: Codable, Sendable, Equatable {
    public let name: String
    public let command: String
    public let args: [String]
    public let env: [String: String]?
    public let enabled: Bool

    public init(name: String, command: String, args: [String] = [], env: [String: String]? = nil, enabled: Bool = true) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
        self.enabled = enabled
    }
}

/// Discovered MCP tool descriptor returned by `tools/list`.
public struct MCPToolDescriptor: Codable, Sendable, Equatable {
    public let server: String
    public let name: String
    public let description: String

    public init(server: String, name: String, description: String) {
        self.server = server
        self.name = name
        self.description = description
    }
}

/// Optional local JSON-RPC 2.0 stdio MCP client reading `~/Library/Application Support/Benson/mcp-servers.json`.
/// Zero overhead when no config file exists or no servers are enabled.
public actor MCPClientManager {
    public static let shared = MCPClientManager()

    private let configURL: URL
    private var cachedConfigMTime: Date?
    private var cachedServers: [MCPServerConfig] = []
    private var nextRequestID: Int = 1

    public static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Benson/mcp-servers.json")
    }

    public init(configURL: URL = MCPClientManager.defaultConfigURL) {
        self.configURL = configURL
    }

    // MARK: - Pure Config & JSON-RPC Framing (Unit-Testable)

    /// Parses either `{"mcpServers": {"name": {"command": "...", "args": [...]}}}` (Claude/Cursor format)
    /// or `{"servers": [{"name": "...", "command": "...", "args": [...]}]}` into normalized configs.
    public nonisolated static func parseConfigData(_ data: Data) -> [MCPServerConfig] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var out: [MCPServerConfig] = []
        if let map = root["mcpServers"] as? [String: [String: Any]] {
            for (name, spec) in map.sorted(by: { $0.key < $1.key }) {
                guard let cmd = spec["command"] as? String, !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let args = spec["args"] as? [String] ?? []
                let env = spec["env"] as? [String: String]
                let enabled = (spec["enabled"] as? Bool) ?? true
                out.append(MCPServerConfig(name: name, command: cmd, args: args, env: env, enabled: enabled))
            }
        }
        if let list = root["servers"] as? [[String: Any]] {
            for spec in list {
                guard let name = spec["name"] as? String, !name.isEmpty,
                      let cmd = spec["command"] as? String, !cmd.isEmpty else { continue }
                let args = spec["args"] as? [String] ?? []
                let env = spec["env"] as? [String: String]
                let enabled = (spec["enabled"] as? Bool) ?? true
                out.append(MCPServerConfig(name: name, command: cmd, args: args, env: env, enabled: enabled))
            }
        }
        return out.filter(\.enabled)
    }

    /// Encodes a single newline-delimited JSON-RPC 2.0 request line.
    public nonisolated static func encodeJSONRPCRequest(
        id: Int,
        method: String,
        params: [String: Any]? = nil
    ) -> Data? {
        var obj: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method
        ]
        if let params { obj["params"] = params }
        guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return nil
        }
        data.append(0x0A)
        return data
    }

    /// Extracts a matching JSON-RPC 2.0 response object by `id` from newline-delimited stdout text.
    public nonisolated static func extractJSONRPCResponse(
        from stdoutText: String,
        expectedID: Int
    ) -> (ok: Bool, result: [String: Any]?, errorMessage: String?)? {
        for rawLine in stdoutText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("{"), let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let idNum = obj["id"] as? NSNumber,
                  idNum.intValue == expectedID else {
                continue
            }
            if let errObj = obj["error"] as? [String: Any] {
                let msg = (errObj["message"] as? String) ?? "MCP server error"
                return (false, nil, msg)
            }
            return (true, obj["result"] as? [String: Any], nil)
        }
        return nil
    }

    /// Extracts human-readable text output from an MCP `tools/call` result dictionary.
    public nonisolated static func formatToolCallResult(_ result: [String: Any]) -> (ok: Bool, text: String) {
        let isError = (result["isError"] as? Bool) ?? false
        if let content = result["content"] as? [[String: Any]] {
            let texts = content.compactMap { item -> String? in
                if let text = item["text"] as? String { return text }
                if let data = item["data"] as? String { return data }
                return nil
            }
            let joined = texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                return (!isError, String(joined.prefix(6000)))
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
           let raw = String(data: data, encoding: .utf8) {
            return (!isError, String(raw.prefix(6000)))
        }
        return (!isError, isError ? "MCP tool returned an error." : "OK")
    }

    // MARK: - Runtime Server Loading & Calls

    public func configuredServers() -> [MCPServerConfig] {
        let path = configURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            cachedConfigMTime = nil
            cachedServers = []
            return []
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let mtime = attrs?[.modificationDate] as? Date
        if let mtime, mtime == cachedConfigMTime {
            return cachedServers
        }
        guard let data = try? Data(contentsOf: configURL) else {
            return []
        }
        let parsed = Self.parseConfigData(data)
        cachedConfigMTime = mtime
        cachedServers = parsed
        return parsed
    }

    /// Compact 1-line summary of configured local MCP servers for the prompt (nil when none configured — zero tokens!).
    public func promptSummary() -> String? {
        let servers = configuredServers()
        guard !servers.isEmpty else { return nil }
        let names = servers.map(\.name).joined(separator: ", ")
        return "Local MCP Servers available (via mcp_call): \(names)"
    }

    /// Lists tools offered by a configured local MCP server via a short-lived stdio JSON-RPC session.
    public func listTools(serverName: String, timeoutSeconds: Double = 6.0) async -> [MCPToolDescriptor] {
        guard let cfg = configuredServers().first(where: { $0.name.caseInsensitiveCompare(serverName) == .orderedSame }) else {
            return []
        }
        let initID = takeID()
        let listID = takeID()
        guard let initReq = Self.encodeJSONRPCRequest(
            id: initID,
            method: "initialize",
            params: [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "Benson", "version": "1.0"]
            ]
        ), let listReq = Self.encodeJSONRPCRequest(id: listID, method: "tools/list", params: [:]) else {
            return []
        }
        let initNotify = Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n".utf8)
        let payload = initReq + initNotify + listReq
        let run = await runStdioExchange(config: cfg, stdinPayload: payload, expectedFinalID: listID, timeoutSeconds: timeoutSeconds)
        guard run.ok,
              let parsed = Self.extractJSONRPCResponse(from: run.stdout, expectedID: listID),
              parsed.ok,
              let tools = parsed.result?["tools"] as? [[String: Any]] else {
            return []
        }
        return tools.compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty else { return nil }
            let desc = (item["description"] as? String) ?? ""
            return MCPToolDescriptor(server: cfg.name, name: name, description: desc)
        }
    }

    /// Calls `tool` on local stdio MCP server `serverName` with JSON object `arguments`.
    public func callTool(
        serverName: String,
        toolName: String,
        argumentsJSON: String? = nil,
        timeoutSeconds: Double = 12.0
    ) async -> ToolExecResult {
        let cleanServer = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTool = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServer.isEmpty, !cleanTool.isEmpty else {
            return ToolExecResult(ok: false, output: "Missing MCP server or tool name.")
        }
        let servers = configuredServers()
        guard let cfg = servers.first(where: { $0.name.caseInsensitiveCompare(cleanServer) == .orderedSame }) else {
            let avail = servers.map(\.name).joined(separator: ", ")
            return ToolExecResult(
                ok: false,
                output: avail.isEmpty
                    ? "No local MCP servers are configured in ~/Library/Application Support/Benson/mcp-servers.json."
                    : "Unknown MCP server \"\(cleanServer)\". Configured: \(avail)"
            )
        }

        var argsObj: [String: Any] = [:]
        if let raw = argumentsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let data = raw.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ToolExecResult(ok: false, output: "Invalid JSON object in mcp_call arguments.")
            }
            argsObj = decoded
        }

        let initID = takeID()
        let callID = takeID()
        guard let initReq = Self.encodeJSONRPCRequest(
            id: initID,
            method: "initialize",
            params: [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "Benson", "version": "1.0"]
            ]
        ), let callReq = Self.encodeJSONRPCRequest(
            id: callID,
            method: "tools/call",
            params: ["name": cleanTool, "arguments": argsObj]
        ) else {
            return ToolExecResult(ok: false, output: "Failed to encode MCP request.")
        }

        let initNotify = Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n".utf8)
        let payload = initReq + initNotify + callReq
        let run = await runStdioExchange(config: cfg, stdinPayload: payload, expectedFinalID: callID, timeoutSeconds: timeoutSeconds)
        guard run.ok else {
            return ToolExecResult(ok: false, output: run.error ?? "MCP server failed to respond.")
        }
        guard let parsed = Self.extractJSONRPCResponse(from: run.stdout, expectedID: callID) else {
            return ToolExecResult(ok: false, output: "MCP server did not return a JSON-RPC response for id \(callID).")
        }
        if !parsed.ok {
            return ToolExecResult(ok: false, output: "MCP error: \(parsed.errorMessage ?? "unknown error")")
        }
        let formatted = Self.formatToolCallResult(parsed.result ?? [:])
        return ToolExecResult(ok: formatted.ok, output: formatted.text)
    }

    private func takeID() -> Int {
        let id = nextRequestID
        nextRequestID += 1
        return id
    }

    private final class StdioCaptureState: @unchecked Sendable {
        private let lock = NSLock()
        private var outData = Data()
        private var errData = Data()
        private var signaled = false
        let doneSema = DispatchSemaphore(value: 0)

        func signalOnce() {
            let shouldSignal: Bool = lock.withLock {
                guard !signaled else { return false }
                signaled = true
                return true
            }
            if shouldSignal { doneSema.signal() }
        }

        func appendStdout(_ chunk: Data) -> String {
            lock.withLock {
                if outData.count < 131_072 {
                    outData.append(chunk.prefix(131_072 - outData.count))
                }
                return String(decoding: outData, as: UTF8.self)
            }
        }

        func appendStderr(_ chunk: Data) {
            lock.withLock {
                if errData.count < 8_192 {
                    errData.append(chunk.prefix(8_192 - errData.count))
                }
            }
        }

        func snapshot() -> (stdout: String, stderr: String) {
            lock.withLock {
                (
                    String(decoding: outData, as: UTF8.self),
                    String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
    }

    private nonisolated func runStdioExchange(
        config: MCPServerConfig,
        stdinPayload: Data,
        expectedFinalID: Int,
        timeoutSeconds: Double
    ) async -> (ok: Bool, stdout: String, error: String?) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                let cmd = config.command.trimmingCharacters(in: .whitespacesAndNewlines)
                if cmd.hasPrefix("/") {
                    proc.executableURL = URL(fileURLWithPath: cmd)
                    proc.arguments = config.args
                } else {
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    proc.arguments = [cmd] + config.args
                }
                var env: [String: String] = [
                    "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                    "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                    "LANG": "en_US.UTF-8"
                ]
                if let customEnv = config.env {
                    for (k, v) in customEnv { env[k] = v }
                }
                proc.environment = env

                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                let capture = StdioCaptureState()

                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        capture.signalOnce()
                        return
                    }
                    let text = capture.appendStdout(chunk)
                    if Self.extractJSONRPCResponse(from: text, expectedID: expectedFinalID) != nil {
                        capture.signalOnce()
                    }
                }
                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        return
                    }
                    capture.appendStderr(chunk)
                }
                proc.terminationHandler = { _ in capture.signalOnce() }

                do {
                    try proc.run()
                } catch {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    cont.resume(returning: (false, "", "Failed to start MCP server '\(config.name)': \(error.localizedDescription)"))
                    return
                }

                inPipe.fileHandleForWriting.write(stdinPayload)
                try? inPipe.fileHandleForWriting.close()

                let timedOut = (capture.doneSema.wait(timeout: .now() + timeoutSeconds) == .timedOut)
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                if proc.isRunning {
                    proc.terminate()
                }
                let final = capture.snapshot()

                if timedOut && Self.extractJSONRPCResponse(from: final.stdout, expectedID: expectedFinalID) == nil {
                    cont.resume(returning: (false, final.stdout, "MCP server '\(config.name)' timed out after \(Int(timeoutSeconds))s\(final.stderr.isEmpty ? "" : " (\(final.stderr.prefix(200)))")"))
                } else {
                    cont.resume(returning: (true, final.stdout, final.stderr.isEmpty ? nil : final.stderr))
                }
            }
        }
    }
}
