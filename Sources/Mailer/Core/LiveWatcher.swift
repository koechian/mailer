import Foundation

/// Keeps one IMAP connection per account sitting in IDLE on the Inbox, so
/// the server tells Mailer about new mail the instant it lands — usually
/// within a second or two. Each ping just calls `onChange`, and the sync
/// engine asks the provider what changed.
///
/// Servers drop an idle connection after about 29 minutes (Gmail) or sooner,
/// so IDLE is renewed every `renewal` seconds; a dropped connection is
/// retried with a growing pause.
struct LiveWatcher {
    let email: String
    /// Opens a connection and signs it in, closing it again if signing in
    /// fails. Throwing before connecting (no saved sign-in) waits out the
    /// pause without touching the server.
    let open: @Sendable () async throws -> IMAPClient
    var renewal: TimeInterval = 9 * 60
    let onChange: @Sendable () async -> Void

    /// Watches until the calling task is cancelled.
    func run() async {
        var backoff: UInt64 = 2
        while !Task.isCancelled {
            var client: IMAPClient?
            do {
                let connected = try await open()
                client = connected
                Log.write("live \(email): connected")
                _ = try await connected.selectInboxUIDNext()
                Log.write("live \(email): watching Inbox (IDLE)")
                backoff = 2
                // Catch anything that arrived while disconnected.
                await onChange()
                while !Task.isCancelled {
                    try await connected.idle(maxSeconds: renewal)
                    guard await connected.idleSupported else { Log.warning("live \(email): server refused IDLE"); break }
                    Log.write("live \(email): Inbox changed, syncing")
                    await onChange()
                }
            } catch {
                Log.warning("live \(email): dropped — \(error.localizedDescription) [\(error)]")
            }
            await client?.disconnect()
            if Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
            backoff = min(backoff * 2, 120)
        }
    }
}
