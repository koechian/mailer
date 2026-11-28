import Foundation
import Network
@testable import Mailer

/// Answers each command line with the reply its handler gives, `*TAG*`
/// replaced by the command's tag.
final class ScriptedServer: @unchecked Sendable {
    let listener: NWListener
    let handler: @Sendable (String) -> String
    private(set) var received: [String] = []
    private let lock = NSLock()

    init(greeting: String, handler: @escaping @Sendable (String) -> String) throws {
        listener = try NWListener(using: .tcp, on: .any)
        self.handler = handler
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.send(content: Data(greeting.utf8), completion: .idempotent)
            self?.read(connection, pending: Data())
        }
    }

    func start() async throws -> UInt16 {
        let ready = AsyncStream<UInt16> { continuation in
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state, let port = listener.port?.rawValue { continuation.yield(port); continuation.finish() }
            }
        }
        listener.start(queue: .global())
        for await port in ready { return port }
        throw IMAPError.notConnected
    }

    var lines: [String] { lock.lock(); defer { lock.unlock() }; return received }

    private func read(_ connection: NWConnection, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, _ in
            guard let self else { return }
            var buffer = pending + (data ?? Data())
            while let r = buffer.firstRange(of: Data("\r\n".utf8)) {
                let line = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                lock.lock(); received.append(line); lock.unlock()
                let tag = line.split(separator: " ").first.map(String.init) ?? ""
                let reply = handler(line).replacingOccurrences(of: "*TAG*", with: tag)
                if !reply.isEmpty { connection.send(content: Data(reply.utf8), completion: .idempotent) }
            }
            if !done { read(connection, pending: buffer) }
        }
    }
}
