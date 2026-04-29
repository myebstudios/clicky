//
//  MCPClient.swift
//  gerer-buddy
//
//  Client for Model Context Protocol (MCP) servers. Supports the two
//  transports almost every real-world MCP server uses on macOS:
//
//  - **stdio** (the default for the official Blender Lab MCP server,
//    BlenderMCP, and most servers shipped via npm/uvx). The client spawns
//    a subprocess and exchanges newline-delimited JSON-RPC over its stdin
//    and stdout. stderr is treated as log output only.
//  - **SSE** (HTTP, legacy). The client opens a long-lived GET /sse
//    stream, receives a per-session messages URL in the first frame,
//    then POSTs JSON-RPC requests there while reading responses back
//    over the still-open SSE stream.
//
//  The two transports look nearly identical above the framing layer:
//  every JSON-RPC request goes out, then a matching response (matched
//  by id) comes back asynchronously and resumes the awaiting caller.
//  We use the same `pendingRequests` dictionary for both.
//
//  Important: Blender's MCP servers are stdio. Port 9876 is the private
//  socket between the stdio MCP server process and the Blender addon —
//  it is NOT an MCP endpoint and will refuse HTTP traffic.
//

import Foundation

// MARK: - Public types

struct MCPTool: Codable {
    let name: String
    let description: String?
    let inputSchema: [String: AnyCodable]
}

struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) { self.value = value }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { value = NSNull() }
        else if let x = try? container.decode(Bool.self) { value = x }
        else if let x = try? container.decode(Int.self) { value = x }
        else if let x = try? container.decode(Double.self) { value = x }
        else if let x = try? container.decode(String.self) { value = x }
        else if let x = try? container.decode([String: AnyCodable].self) { value = x.mapValues { $0.value } }
        else if let x = try? container.decode([AnyCodable].self) { value = x.map { $0.value } }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "AnyCodable: unsupported type") }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if value is NSNull { try container.encodeNil() }
        else if let x = value as? Bool { try container.encode(x) }
        else if let x = value as? Int { try container.encode(x) }
        else if let x = value as? Double { try container.encode(x) }
        else if let x = value as? String { try container.encode(x) }
        else if let x = value as? [String: Any] { try container.encode(x.mapValues { AnyCodable($0) }) }
        else if let x = value as? [Any] { try container.encode(x.map { AnyCodable($0) }) }
    }
}

extension AnyCodable: Equatable {
    static func == (lhs: AnyCodable, rhs: AnyCodable) -> Bool {
        switch (lhs.value, rhs.value) {
        case (let left as String, let right as String):
            return left == right
        case (let left as Int, let right as Int):
            return left == right
        case (let left as Double, let right as Double):
            return left == right
        case (let left as Bool, let right as Bool):
            return left == right
        case (_ as NSNull, _ as NSNull):
            return true
        default:
            let leftDescription = String(describing: lhs.value)
            let rightDescription = String(describing: rhs.value)
            return leftDescription == rightDescription
        }
    }
}

extension MCPTool {
    enum CodingKeys: String, CodingKey { case name, description, inputSchema }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        description = try? container.decode(String.self, forKey: .description)
        inputSchema = (try? container.decode([String: AnyCodable].self, forKey: .inputSchema)) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(description, forKey: .description)
        try container.encode(inputSchema, forKey: .inputSchema)
    }
}

enum MCPClientError: Error, LocalizedError {
    case notConfigured(String)
    case connectFailed(String)
    case requestFailed(String)
    case timedOut
    case serverError(code: Int, message: String)
    case subprocessExited(status: Int32, stderr: String)

    var errorDescription: String? {
        switch self {
        case .notConfigured(let m):           return m
        case .connectFailed(let r):           return "connect failed: \(r)"
        case .requestFailed(let r):           return "request failed: \(r)"
        case .timedOut:                       return "request timed out"
        case .serverError(let c, let m):      return "server error \(c): \(m)"
        case .subprocessExited(let s, let e): return "MCP server exited (status \(s)). stderr: \(e.prefix(400))"
        }
    }
}

// MARK: - Client

@MainActor
final class MCPClient {
    private let server: MCPServerEntry

    private var transport: MCPTransport?
    private var nextRequestId: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var isInitialized: Bool = false

    private static let requestTimeoutSeconds: TimeInterval = 30
    private static let mutatingToolTimeoutSeconds: TimeInterval = 60
    private static let connectTimeoutSeconds: TimeInterval = 10
    private static let initializeTimeoutSeconds: TimeInterval = 30

    init(server: MCPServerEntry) {
        self.server = server
    }

    deinit {
        // We can't hop back to the main actor from a nonisolated deinit,
        // so capture the transport and shut it down on a detached task.
        // The transport's shutdown is idempotent and only needs the main
        // actor for state cleanup; pipes/process tear down fine from there.
        if let transport = transport {
            Task { @MainActor in transport.shutdown() }
        }
    }

    // MARK: - Public API

    func listTools() async throws -> [MCPTool] {
        try await ensureConnectedAndInitialized()
        let result = try await sendRequest(method: "tools/list", params: [:])
        guard let toolsArray = result["tools"] as? [[String: Any]] else { return [] }
        let toolsData = try JSONSerialization.data(withJSONObject: toolsArray)
        return (try? JSONDecoder().decode([MCPTool].self, from: toolsData)) ?? []
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        try await ensureConnectedAndInitialized()
        let params: [String: Any] = ["name": name, "arguments": arguments]
        let timeout = Self.timeoutForToolCall(named: name)
        let result = try await sendRequest(method: "tools/call", params: params, timeoutOverride: timeout)

        if let isError = result["isError"] as? Bool, isError == true,
           let content = result["content"] as? [[String: Any]] {
            throw MCPClientError.requestFailed(content.compactMap { $0["text"] as? String }.joined(separator: " "))
        }
        guard let content = result["content"] as? [[String: Any]] else { return "" }
        return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    private static func timeoutForToolCall(named toolName: String) -> TimeInterval {
        let lowerToolName = toolName.lowercased()
        if lowerToolName.contains("execute") || lowerToolName.contains("render") {
            return mutatingToolTimeoutSeconds
        }
        return requestTimeoutSeconds
    }

    func disconnect() {
        transport?.shutdown()
        transport = nil
        isInitialized = false
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: MCPClientError.connectFailed("client disconnected"))
        }
        pendingRequests.removeAll()
    }

    // MARK: - Connection lifecycle

    private func ensureConnectedAndInitialized() async throws {
        if transport == nil {
            try await openTransport()
        }
        if !isInitialized {
            try await performInitializeHandshake()
        }
    }

    private func openTransport() async throws {
        let frameSink: @MainActor (MCPInboundFrame) -> Void = { [weak self] frame in
            self?.handleInboundFrame(frame)
        }
        let exitSink: @MainActor (String) -> Void = { [weak self] reason in
            self?.handleTransportClosed(reason: reason)
        }

        switch server.transport {
        case .stdio:
            let stdio = try MCPStdioTransport(
                command: server.command,
                arguments: server.arguments,
                environmentVariables: server.environmentVariables ?? [:],
                onFrame: frameSink,
                onExit: exitSink
            )
            try await stdio.start(timeout: Self.connectTimeoutSeconds)
            self.transport = stdio
        case .sse:
            guard let urlString = server.url, let url = URL(string: urlString) else {
                throw MCPClientError.notConfigured("MCP server has no URL configured.")
            }
            let sse = MCPSSETransport(sseURL: url, sseURLString: urlString, onFrame: frameSink, onExit: exitSink)
            try await sse.start(timeout: Self.connectTimeoutSeconds)
            self.transport = sse
        }
        print("🧩 MCP[\(server.displayName)]: \(server.transport.rawValue) transport ready")
    }

    private func performInitializeHandshake() async throws {
        // Initialization can take a while for heavy servers (e.g. Blender).
        _ = try await sendRequest(method: "initialize", params: [
            "protocolVersion": "2024-11-05",
            "capabilities": [
                "roots": ["listChanged": false],
                "sampling": [:]
            ],
            "clientInfo": ["name": "gerer-buddy", "version": "1.0.0"]
        ], timeoutOverride: Self.initializeTimeoutSeconds)
        try? await sendNotification(method: "notifications/initialized", params: [:])
        isInitialized = true
        print("🧩 MCP[\(server.displayName)]: initialize handshake complete")
    }

    // MARK: - JSON-RPC routing

    @discardableResult
    private func sendRequest(method: String, params: [String: Any], timeoutOverride: TimeInterval? = nil) async throws -> [String: Any] {
        guard let transport = transport else {
            throw MCPClientError.connectFailed("transport not open")
        }
        let id = nextRequestId
        nextRequestId += 1

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)

        // Race the response against a timeout. The first to finish wins; the
        // other is cancelled. If the timeout wins we also clean the pending
        // request so a late arrival doesn't try to resume an already-resumed
        // continuation.
        return try await withThrowingTaskGroup(of: [String: Any].self) { group in
            group.addTask { [weak self] in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
                    Task { @MainActor [weak self] in
                        guard let self else {
                            continuation.resume(throwing: MCPClientError.connectFailed("client deallocated"))
                            return
                        }
                        self.pendingRequests[id] = continuation
                        do {
                            try await transport.send(body)
                        } catch {
                            if let pending = self.pendingRequests.removeValue(forKey: id) {
                                pending.resume(throwing: error)
                            }
                        }
                    }
                }
            }
            let timeout = timeoutOverride ?? Self.requestTimeoutSeconds
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw MCPClientError.timedOut
            }
            do {
                if let result = try await group.next() {
                    group.cancelAll()
                    return result
                }
            } catch {
                group.cancelAll()
                await MainActor.run {
                    if let pending = pendingRequests.removeValue(forKey: id) {
                        pending.resume(throwing: error)
                    }
                }
                throw error
            }
            throw MCPClientError.timedOut
        }
    }

    private func sendNotification(method: String, params: [String: Any]) async throws {
        guard let transport = transport else { throw MCPClientError.connectFailed("transport not open") }
        let payload: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        let body = try JSONSerialization.data(withJSONObject: payload)
        try await transport.send(body)
    }

    // MARK: - Inbound dispatch

    private func handleInboundFrame(_ frame: MCPInboundFrame) {
        switch frame {
        case .json(let json):
            // Notifications carry no id.
            guard let id = json["id"] as? Int else {
                if let method = json["method"] as? String {
                    print("🧩 MCP[\(server.displayName)]: notification \(method)")
                }
                return
            }
            guard let continuation = pendingRequests.removeValue(forKey: id) else {
                print("🧩 MCP[\(server.displayName)]: response for unknown id \(id), dropping")
                return
            }
            if let error = json["error"] as? [String: Any] {
                let code = (error["code"] as? Int) ?? -1
                let message = (error["message"] as? String) ?? "unknown error"
                continuation.resume(throwing: MCPClientError.serverError(code: code, message: message))
            } else if let result = json["result"] as? [String: Any] {
                continuation.resume(returning: result)
            } else {
                continuation.resume(returning: [:])
            }
        case .stderrLine(let line):
            // stdio servers chatter on stderr — log it, don't fail.
            print("🧩 MCP[\(server.displayName)] stderr: \(line)")
        }
    }

    private func handleTransportClosed(reason: String) {
        print("🧩 MCP[\(server.displayName)]: transport closed (\(reason))")
        let toFail = pendingRequests
        pendingRequests.removeAll()
        for (_, continuation) in toFail {
            continuation.resume(throwing: MCPClientError.connectFailed(reason))
        }
        isInitialized = false
        transport = nil
    }
}

// MARK: - Transport protocol & frame model

/// One inbound frame from a transport. JSON for JSON-RPC traffic; stderr
/// lines are only relevant for stdio but pass through the same channel.
enum MCPInboundFrame {
    case json([String: Any])
    case stderrLine(String)
}

/// Common transport interface so the JSON-RPC engine doesn't care
/// whether it's reading from a subprocess or an SSE stream.
@MainActor
protocol MCPTransport: AnyObject {
    func start(timeout seconds: TimeInterval) async throws
    func send(_ data: Data) async throws
    func shutdown()
}

// MARK: - SSE transport

@MainActor
final class MCPSSETransport: MCPTransport {
    private let sseURL: URL
    private let sseURLString: String
    private var session: URLSession?
    private var messageEndpoint: URL?
    private var readerTask: Task<Void, Never>?
    private var endpointReadyContinuation: CheckedContinuation<URL, Error>?

    private let onFrame: @MainActor (MCPInboundFrame) -> Void
    private let onExit: @MainActor (String) -> Void

    init(sseURL: URL,
         sseURLString: String,
         onFrame: @escaping @MainActor (MCPInboundFrame) -> Void,
         onExit: @escaping @MainActor (String) -> Void) {
        self.sseURL = sseURL
        self.sseURLString = sseURLString
        self.onFrame = onFrame
        self.onExit = onExit
    }

    func start(timeout seconds: TimeInterval) async throws {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 0
        config.timeoutIntervalForResource = 0
        config.httpAdditionalHeaders = ["Accept": "text/event-stream"]
        let session = URLSession(configuration: config)
        self.session = session

        // Wait for the first `event: endpoint` SSE frame, with a timeout so
        // a non-MCP HTTP server doesn't hang us.
        let endpointURL: URL = try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask { [weak self] in
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                    Task { @MainActor [weak self] in
                        guard let self else {
                            cont.resume(throwing: MCPClientError.connectFailed("transport deallocated"))
                            return
                        }
                        self.endpointReadyContinuation = cont
                        self.readerTask = Task { [weak self] in
                            await self?.runReader(session: session)
                        }
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw MCPClientError.connectFailed("SSE endpoint frame not received within \(Int(seconds))s")
            }
            for try await url in group {
                group.cancelAll()
                return url
            }
            throw MCPClientError.connectFailed("SSE start failed")
        }
        self.messageEndpoint = endpointURL
    }

    func send(_ data: Data) async throws {
        guard let endpoint = messageEndpoint else {
            throw MCPClientError.connectFailed("SSE endpoint not yet known")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        request.timeoutInterval = 15

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw MCPClientError.requestFailed("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1) from messages endpoint")
        }
    }

    func shutdown() {
        readerTask?.cancel()
        readerTask = nil
        session?.invalidateAndCancel()
        session = nil
        messageEndpoint = nil
        // If start is still awaiting endpoint, fail it so callers don't hang.
        endpointReadyContinuation?.resume(throwing: MCPClientError.connectFailed("shutdown"))
        endpointReadyContinuation = nil
    }

    private func runReader(session: URLSession) async {
        do {
            var request = URLRequest(url: sseURL)
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                await fail(.connectFailed("SSE returned HTTP \(code)"))
                return
            }

            var currentEventName = ""
            var currentDataLines: [String] = []

            for try await line in stream.lines {
                if Task.isCancelled { return }
                if line.isEmpty {
                    let eventName = currentEventName.isEmpty ? "message" : currentEventName
                    let payload = currentDataLines.joined(separator: "\n")
                    if !payload.isEmpty {
                        await dispatch(eventName: eventName, payload: payload)
                    }
                    currentEventName = ""
                    currentDataLines.removeAll(keepingCapacity: true)
                    continue
                }
                if line.hasPrefix(":") { continue }
                if line.hasPrefix("event:") {
                    currentEventName = String(line.dropFirst("event:".count)).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    currentDataLines.append(String(line.dropFirst("data:".count)).trimmingCharacters(in: .whitespaces))
                }
            }
            await onClosed("SSE stream ended")
        } catch {
            await onClosed("SSE error: \(error.localizedDescription)")
        }
    }

    private func dispatch(eventName: String, payload: String) async {
        if eventName == "endpoint" {
            if let resolved = URL(string: payload, relativeTo: URL(string: sseURLString))?.absoluteURL {
                let cont = endpointReadyContinuation
                endpointReadyContinuation = nil
                cont?.resume(returning: resolved)
            } else {
                await fail(.connectFailed("could not resolve endpoint URL '\(payload)'"))
            }
            return
        }
        if let data = payload.data(using: .utf8),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            onFrame(.json(json))
        }
    }

    private func fail(_ error: MCPClientError) async {
        let cont = endpointReadyContinuation
        endpointReadyContinuation = nil
        cont?.resume(throwing: error)
        await onClosed(error.localizedDescription ?? "unknown")
    }

    private func onClosed(_ reason: String) async {
        onExit(reason)
    }
}

// MARK: - stdio transport

/// Spawns the MCP server as a subprocess and exchanges newline-delimited
/// JSON-RPC over stdin/stdout. We launch the command via a login shell
/// (`/bin/zsh -lc "<cmd> <args>"`) so the user's PATH (homebrew, uvx,
/// asdf, etc.) is loaded the same way it would be in their terminal.
/// Without that, `uvx` and `npx` typically aren't on PATH.
@MainActor
final class MCPStdioTransport: MCPTransport {
    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private var stdoutReaderTask: Task<Void, Never>?
    private var stderrReaderTask: Task<Void, Never>?

    private var firstFrameReceivedContinuation: CheckedContinuation<Void, Error>?
    private var firstFrameSeen: Bool = false

    private let onFrame: @MainActor (MCPInboundFrame) -> Void
    private let onExit: @MainActor (String) -> Void

    private var capturedStderr: String = ""

    init(command: String,
         arguments: [String],
         environmentVariables: [String: String],
         onFrame: @escaping @MainActor (MCPInboundFrame) -> Void,
         onExit: @escaping @MainActor (String) -> Void) throws {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw MCPClientError.notConfigured("stdio MCP server has no command configured.")
        }

        // Compose a single shell-quoted command line. We need the user's
        // real PATH so things like `uvx`, `npx`, and `pipx` resolve. The
        // tricky bit: zsh's `-l` flag (login) sources `.zprofile` and
        // `.zlogin` but NOT `.zshrc` — and most users set PATH in `.zshrc`.
        // We can't use `-i` (interactive) because piped stdin breaks zle.
        // Solution: explicitly source `.zshrc` ourselves, then prepend the
        // canonical install locations for uv, homebrew, and pipx so even
        // a freshly-installed `uv` (which may not have rehashed PATH yet)
        // is reachable.
        let userCommand = ([trimmed] + arguments).map(MCPStdioTransport.shellQuote).joined(separator: " ")
        let pathPrefix = #"export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH""#
        let sourceLines = #"[ -f "$HOME/.zprofile" ] && source "$HOME/.zprofile" >/dev/null 2>&1; [ -f "$HOME/.zshrc" ] && source "$HOME/.zshrc" >/dev/null 2>&1; true"#
        let shellCommand = "\(sourceLines); \(pathPrefix); exec \(userCommand)"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // -l = login shell (so it loads .zprofile + .zlogin), -c = run
        // this command. We pre-source .zshrc inside the command itself
        // (above) since `-l` alone doesn't load it.
        process.arguments = ["-lc", shellCommand]
        process.environment = ProcessInfo.processInfo.environment.merging(environmentVariables) { _, customValue in
            customValue
        }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.onFrame = onFrame
        self.onExit = onExit
    }

    func start(timeout seconds: TimeInterval) async throws {
        // Watch for unexpected subprocess exit so we can fail fast.
        process.terminationHandler = { [weak self] watchedProcess in
            let status = watchedProcess.terminationStatus
            Task { @MainActor [weak self] in
                self?.handleProcessExit(status: status)
            }
        }

        do {
            try process.run()
        } catch {
            throw MCPClientError.connectFailed("could not launch MCP subprocess: \(error.localizedDescription)")
        }
        print("🧩 MCP stdio: launched pid=\(process.processIdentifier) (\(process.arguments?.last ?? ""))")

        // Spin up readers BEFORE we try to do anything else, so any startup
        // banner the server emits gets captured.
        stdoutReaderTask = Task.detached(priority: .userInitiated) { [stdoutPipe] in
            await Self.runStdoutReader(handle: stdoutPipe.fileHandleForReading) { [weak self] frame in
                await self?.handleStdoutFrame(frame)
            }
        }
        stderrReaderTask = Task.detached(priority: .userInitiated) { [stderrPipe] in
            await Self.runLineReader(handle: stderrPipe.fileHandleForReading) { [weak self] line in
                await self?.handleStderrLine(line)
            }
        }

        // We don't wait for a "ready" frame here — many MCP servers stay
        // silent until they receive `initialize`. Instead, the JSON-RPC
        // engine will issue `initialize` as the first request and the
        // request timeout governs liveness. So just confirm the process
        // didn't immediately crash.
        try? await Task.sleep(nanoseconds: 250_000_000)
        if !process.isRunning {
            throw MCPClientError.subprocessExited(status: process.terminationStatus, stderr: capturedStderr)
        }
        _ = seconds // currently unused for stdio; reserved if we add a ready-probe later
    }

    func send(_ data: Data) async throws {
        // Ensure exactly one terminator. BlenderMCP and the installed
        // Affinity bridge both accept newline-delimited JSON over stdio.
        var payload = data
        if payload.last != 0x0a {
            payload.append(0x0a)
        }
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: payload)
        } catch {
            throw MCPClientError.requestFailed("write to MCP stdin failed: \(error.localizedDescription)")
        }
    }

    func shutdown() {
        // Clear the handler so we don't get recursive callbacks if we terminate manually
        process.terminationHandler = nil

        stdoutReaderTask?.cancel()
        stderrReaderTask?.cancel()

        if process.isRunning {
            process.terminate()
        }
        try? stdinPipe.fileHandleForWriting.close()
    }

    // MARK: - Inbound parsing

    private func handleStdoutFrame(_ rawFrame: String) {
        let frame = rawFrame.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !frame.isEmpty else { return }
        guard let data = frame.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // Not JSON — likely a stray banner. Surface as stderr-ish so the
            // user sees it in the console without confusing the JSON-RPC engine.
            onFrame(.stderrLine("non-JSON stdout: \(frame.prefix(200))"))
            return
        }
        firstFrameSeen = true
        onFrame(.json(json))
    }

    private func handleStderrLine(_ rawLine: String) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        // Keep a small buffer so a fast-exit failure can be surfaced to the user.
        if capturedStderr.count < 4_000 {
            capturedStderr += (capturedStderr.isEmpty ? "" : "\n") + line
        }
        onFrame(.stderrLine(line))
    }

    private func handleProcessExit(status: Int32) {
        // Already reported as transport-closed via onExit; include the exit
        // status and a tail of stderr so the user can debug install issues.
        // For the most common cases (status 127 = command not found), give
        // a one-line install hint so the user isn't left guessing.
        let stderrTail = capturedStderr.split(separator: "\n").suffix(3).joined(separator: " | ")
        var summary = "MCP server exited (status \(status)). \(stderrTail)"
        let lower = capturedStderr.lowercased()
        if status == 127 || lower.contains("command not found") {
            if lower.contains("uvx") {
                summary += "\nTip: install uv first — run `brew install uv` in Terminal, then toggle this server back on."
            } else if lower.contains("npx") {
                summary += "\nTip: install Node.js first (it ships with npx) — `brew install node`."
            }
        }
        // Ensure we clean up any pending readers and state
        shutdown()
        onExit(summary)
    }

    // MARK: - Pipe readers (detached, run on a background task)

    /// Reads either MCP Content-Length framed stdout or newline-delimited
    /// JSON. Official SDK servers use Content-Length; some lightweight
    /// servers emit one JSON object per line.
    private static func runStdoutReader(handle: FileHandle, frameHandler: @escaping (String) async -> Void) async {
        var buffer = Data()
        do {
            for try await byte in handle.bytes {
                if Task.isCancelled { break }
                buffer.append(byte)

                while true {
                    if let frame = popContentLengthFrame(from: &buffer) {
                        await frameHandler(frame)
                        continue
                    }

                    if bufferStartsWithContentLengthHeader(buffer) {
                        break
                    }

                    guard let newlineRange = buffer.firstRange(of: Data([0x0a])) else { break }
                    let lineData = buffer.subdata(in: buffer.startIndex..<newlineRange.lowerBound)
                    buffer.removeSubrange(buffer.startIndex..<newlineRange.upperBound)
                    if let line = String(data: lineData, encoding: .utf8),
                       !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        await frameHandler(line)
                    }
                }
            }
        } catch {
            // EOF or pipe closed — exit quietly.
        }
    }

    private static func popContentLengthFrame(from buffer: inout Data) -> String? {
        let crlfTerminator = Data([0x0d, 0x0a, 0x0d, 0x0a])
        let lfTerminator = Data([0x0a, 0x0a])
        let headerRange = buffer.firstRange(of: crlfTerminator) ?? buffer.firstRange(of: lfTerminator)
        guard let headerRange else { return nil }

        let headerData = buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8),
              headerText.localizedCaseInsensitiveContains("Content-Length:") else {
            return nil
        }

        let contentLength = headerText
            .components(separatedBy: .newlines)
            .compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, parts[0].localizedCaseInsensitiveCompare("Content-Length") == .orderedSame else {
                    return nil
                }
                return Int(parts[1])
            }
            .first
        guard let contentLength else { return nil }

        let bodyStart = headerRange.upperBound
        let bodyEnd = bodyStart + contentLength
        guard buffer.count >= bodyEnd else { return nil }

        let bodyData = buffer.subdata(in: bodyStart..<bodyEnd)
        buffer.removeSubrange(buffer.startIndex..<bodyEnd)
        return String(data: bodyData, encoding: .utf8)
    }

    private static func bufferStartsWithContentLengthHeader(_ buffer: Data) -> Bool {
        let prefixLength = min(buffer.count, 32)
        guard prefixLength > 0,
              let prefix = String(data: buffer.prefix(prefixLength), encoding: .utf8) else {
            return false
        }
        return prefix.lowercased().hasPrefix("content-length:")
    }

    private static func runLineReader(handle: FileHandle, lineHandler: @escaping (String) async -> Void) async {
        do {
            // handle.bytes.lines is the modern, non-blocking way to read lines.
            // It automatically handles buffering and Unicode decoding.
            for try await line in handle.bytes.lines {
                if Task.isCancelled { break }
                await lineHandler(line)
            }
        } catch {
            // EOF or pipe closed — exit quietly.
        }
    }

    /// Conservative single-quote-then-escape shell quoter. Good enough for
    /// command/arg pairs the user typed into the panel; rejects nothing.
    private static func shellQuote(_ raw: String) -> String {
        if raw.isEmpty { return "''" }
        // If it's already safe (no shell metas), leave it bare.
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789@%+=:,./-_")
        if raw.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return raw
        }
        let escaped = raw.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

}
