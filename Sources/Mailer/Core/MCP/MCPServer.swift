import Foundation
import Network
import Security

/// Local-only Streamable HTTP MCP server (`http://127.0.0.1:<port>/mcp`).
///
/// Security model:
/// * Binds strictly to IPv4 loopback (`127.0.0.1`), never LAN interfaces.
/// * Off by default until enabled in Settings → MCP Server.
/// * Every request must carry `Authorization: Bearer <token>` (compared in
///   constant time); requests with a browser `Origin` header or non-loopback
///   `Host` header are rejected to block CSRF and DNS rebinding.
final class MCPServer: @unchecked Sendable {

    static let shared = MCPServer()
    static let defaultPort: UInt16 = 41731
    static let tokenKeychainAccount = "mailer.mcp.token"

    private let queue = DispatchQueue(label: "mailer.mcp.server")
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var service: MCPService?
    private var expectedToken: String = ""
    private var boundPort: UInt16 = 0
    private var running = false
    private var lastError: String?

    var isRunning: Bool { stateLock.withLock { running } }
    var activePort: UInt16 { stateLock.withLock { boundPort } }
    var errorMessage: String? { stateLock.withLock { lastError } }

    // MARK: Token management

    /// Returns the persisted Bearer token from the Keychain, generating one on first use.
    static func currentToken() -> String {
        if let existing = Keychain.get(tokenKeychainAccount), !existing.isEmpty {
            return existing
        }
        return regenerateToken()
    }

    /// Generates and persists a fresh 256-bit Bearer token.
    @discardableResult
    static func regenerateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        Keychain.set(token, for: tokenKeychainAccount)
        return token
    }

    /// Ready-to-paste MCP client configuration snippet (Claude Code, Cursor, T3 Code, etc.).
    static func clientConfigJSON(port: UInt16, token: String) -> String {
        """
        {
          "mcpServers": {
            "mailer": {
              "type": "http",
              "url": "http://127.0.0.1:\(port)/mcp",
              "headers": {
                "Authorization": "Bearer \(token)"
              }
            }
          }
        }
        """
    }

    // MARK: Lifecycle

    /// Starts listening on `127.0.0.1:<port>`. Pass `port == 0` in tests to
    /// obtain an OS-assigned ephemeral port.
    @discardableResult
    func start(port: UInt16 = defaultPort, token: String, service: MCPService) async throws -> UInt16 {
        stop()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let endpointPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: endpointPort)

        let nwListener = try NWListener(using: params)
        stateLock.withLock {
            self.service = service
            self.expectedToken = token
            self.listener = nwListener
            self.lastError = nil
        }

        nwListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        let actualPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = OnceFlag()
            nwListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let p = nwListener.port?.rawValue ?? port
                    self?.stateLock.withLock {
                        self?.running = true
                        self?.boundPort = p
                        self?.lastError = nil
                    }
                    Log.write("mcp: listening on 127.0.0.1:\(p)")
                    resumed.run { cont.resume(returning: p) }
                case .failed(let error):
                    self?.stateLock.withLock {
                        self?.running = false
                        self?.boundPort = 0
                        self?.lastError = error.localizedDescription
                    }
                    Log.error("mcp: listener failed", error)
                    nwListener.cancel()
                    resumed.run { cont.resume(throwing: error) }
                case .cancelled:
                    self?.stateLock.withLock {
                        self?.running = false
                        self?.boundPort = 0
                    }
                    resumed.run { cont.resume(throwing: MailerError("MCP server stopped before starting.")) }
                default:
                    break
                }
            }
            nwListener.start(queue: queue)
        }
        return actualPort
    }

    func updateToken(_ token: String) {
        stateLock.withLock { self.expectedToken = token }
    }

    func stop() {
        let existing: NWListener? = stateLock.withLock {
            let l = listener
            listener = nil
            running = false
            boundPort = 0
            return l
        }
        existing?.cancel()
        if existing != nil { Log.write("mcp: stopped") }
    }

    // MARK: Connection handling

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        readHTTPRequest(from: connection, buffer: Data())
    }

    private static let maxRequestBytes = 2 * 1024 * 1024

    private func readHTTPRequest(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }
            var next = buffer
            if let data { next.append(data) }
            if next.count > Self.maxRequestBytes {
                self.sendHTTP(on: connection, status: "413 Payload Too Large", body: Data("Payload too large".utf8), contentType: "text/plain")
                return
            }
            switch HTTPRequestParser.parse(next) {
            case .complete(let request):
                Task { await self.handle(request, on: connection) }
            case .malformed:
                self.sendHTTP(on: connection, status: "400 Bad Request", body: Data("Malformed HTTP request".utf8), contentType: "text/plain")
            case .incomplete:
                if isComplete {
                    connection.cancel()
                } else {
                    self.readHTTPRequest(from: connection, buffer: next)
                }
            }
        }
    }

    private func handle(_ request: HTTPRequest, on connection: NWConnection) async {
        // Reject browser cross-origin requests (CSRF / DNS rebinding defence).
        if request.header("origin") != nil {
            sendHTTP(on: connection, status: "403 Forbidden", body: Data("Cross-origin requests are not allowed.".utf8), contentType: "text/plain")
            return
        }
        // Verify Host is loopback when supplied.
        if let host = request.header("host"), !Self.isLoopbackHost(host) {
            sendHTTP(on: connection, status: "403 Forbidden", body: Data("Host not allowed.".utf8), contentType: "text/plain")
            return
        }

        let (token, service) = stateLock.withLock { (expectedToken, self.service) }
        guard Self.isAuthorized(header: request.header("authorization"), expectedToken: token) else {
            sendHTTP(on: connection, status: "401 Unauthorized",
                     extraHeaders: ["WWW-Authenticate": "Bearer realm=\"Mailer MCP\""],
                     body: Data("Unauthorized".utf8), contentType: "text/plain")
            return
        }

        guard request.path == "/mcp" || request.path == "/mcp/" else {
            sendHTTP(on: connection, status: "404 Not Found", body: Data("Not found".utf8), contentType: "text/plain")
            return
        }

        switch request.method {
        case "POST":
            guard let service else {
                sendHTTP(on: connection, status: "503 Service Unavailable", body: Data("MCP service unavailable".utf8), contentType: "text/plain")
                return
            }
            if let response = await service.handle(data: request.body) {
                var headers: [String: String] = [:]
                if let session = request.header("mcp-session-id"), !session.isEmpty {
                    headers["Mcp-Session-Id"] = session
                } else if Self.isInitializeRequest(request.body) {
                    headers["Mcp-Session-Id"] = UUID().uuidString.lowercased()
                }
                sendHTTP(on: connection, status: "200 OK", extraHeaders: headers,
                         body: MCPProtocol.encode(response), contentType: "application/json; charset=utf-8")
            } else {
                sendHTTP(on: connection, status: "202 Accepted", body: Data(), contentType: "text/plain")
            }

        case "DELETE":
            sendHTTP(on: connection, status: "200 OK", body: Data(), contentType: "text/plain")

        case "GET":
            // Stateless Streamable HTTP server: SSE stream not opened on GET.
            sendHTTP(on: connection, status: "405 Method Not Allowed",
                     extraHeaders: ["Allow": "POST, DELETE"],
                     body: Data("Use POST /mcp for JSON-RPC requests.".utf8), contentType: "text/plain")

        default:
            sendHTTP(on: connection, status: "405 Method Not Allowed",
                     extraHeaders: ["Allow": "POST, DELETE"],
                     body: Data("Method not allowed.".utf8), contentType: "text/plain")
        }
    }

    private func sendHTTP(on connection: NWConnection, status: String, extraHeaders: [String: String] = [:],
                          body: Data, contentType: String) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n"
        for (k, v) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: Security helpers

    static func isLoopbackHost(_ hostHeader: String) -> Bool {
        let host = hostHeader.trimmingCharacters(in: .whitespaces).lowercased()
        if host == "127.0.0.1" || host == "localhost" || host == "[::1]" { return true }
        if host.hasPrefix("127.0.0.1:") || host.hasPrefix("localhost:") || host.hasPrefix("[::1]:") { return true }
        return false
    }

    static func isAuthorized(header: String?, expectedToken: String) -> Bool {
        guard !expectedToken.isEmpty, let header else { return false }
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
        return timingSafeEqual(String(parts[1]), expectedToken)
    }

    static func timingSafeEqual(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8), rhs = Array(b.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(lhs, rhs) { diff |= x ^ y }
        return diff == 0
    }

    private static func isInitializeRequest(_ body: Data) -> Bool {
        struct Probe: Decodable { let method: String? }
        return (try? JSONDecoder().decode(Probe.self, from: body))?.method == "initialize"
    }
}

// MARK: - Minimal HTTP/1.1 request parser

struct HTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

enum HTTPRequestParser {
    enum Outcome { case incomplete, complete(HTTPRequest), malformed }

    private static let separator = Data("\r\n\r\n".utf8)

    static func parse(_ data: Data) -> Outcome {
        guard let sepRange = data.range(of: separator) else { return .incomplete }
        let headData = data[data.startIndex..<sepRange.lowerBound]
        guard let headString = String(data: headData, encoding: .utf8) else { return .malformed }
        let lines = headString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .malformed }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .malformed }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
        guard contentLength >= 0 else { return .malformed }
        let bodyStart = sepRange.upperBound
        let available = data.endIndex - bodyStart
        guard available >= contentLength else { return .incomplete }
        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
        return .complete(HTTPRequest(method: method, path: path, headers: headers, body: body))
    }
}

private final class OnceFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func run(_ body: () -> Void) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        body()
    }
}
