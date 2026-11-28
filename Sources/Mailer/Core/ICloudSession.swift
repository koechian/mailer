import Foundation

/// An iCloud account's sign-in: the IMAP user name that worked and the
/// app-specific password, kept together in the Keychain.
struct ICloudCredentials: Codable, Sendable {
    var username: String
    var password: String

    static let imapHost = "imap.mail.me.com"
    static let smtpHost = "smtp.mail.me.com"

    private static func key(_ email: String) -> String { "icloud:\(email.lowercased())" }

    static func load(_ email: String) -> ICloudCredentials? {
        Keychain.get(key(email)).flatMap { try? JSONDecoder().decode(ICloudCredentials.self, from: Data($0.utf8)) }
    }

    func save(for email: String) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        Keychain.set(String(decoding: data, as: UTF8.self), for: Self.key(email))
    }

    static func delete(_ email: String) { Keychain.delete(key(email)) }

    /// Opens a connection to iCloud's IMAP server and signs it in, closing
    /// it again if signing in fails.
    func openConnection(email: String) async throws -> IMAPClient {
        let client = IMAPClient(host: Self.imapHost, port: 993, email: email)
        do {
            try await client.connect()
            try await client.login(username: username, password: password)
            return client
        } catch {
            await client.disconnect()
            throw error
        }
    }

    /// Signs in once to check the password, trying the user names iCloud
    /// accepts: the part before the @ (Apple's instruction for IMAP), then
    /// the whole address. A custom-domain address signs in with the account's
    /// @icloud.com address, which the person enters as `username`. Returns
    /// the credentials that worked.
    static func verify(email: String, username: String?, password: String) async throws -> ICloudCredentials {
        let address = (username?.isEmpty == false ? username! : email).lowercased()
        let localPart = String(address.split(separator: "@").first ?? Substring(address))
        var lastError: Error = IMAPError.authFailed("no user name")
        // iCloud closes the connection after a failed sign-in, so each try
        // opens its own.
        for candidate in [localPart, address] where !candidate.isEmpty {
            let credentials = ICloudCredentials(username: candidate, password: password)
            do {
                let client = try await credentials.openConnection(email: email)
                await client.disconnect()
                return credentials
            } catch let error as IMAPError {
                guard case .authFailed = error else { throw error }
                lastError = error
            }
        }
        throw lastError
    }
}

/// Where an iCloud account's sync has reached, per folder: kept as the
/// account's `syncState`.
struct ICloudSyncState: Codable, Equatable, Sendable {
    struct Folder: Codable, Equatable, Sendable {
        var name: String
        var uidValidity: UInt32
        /// Mail with a UID from here on has not been seen yet.
        var uidNext: UInt32
        /// Flag changes after this mod-sequence have not been applied yet.
        var highestModseq: UInt64?
        var messages: Int
    }

    /// Keyed by the role's raw value (`inbox`, `sent`, …).
    var folders: [String: Folder] = [:]

    subscript(role: MailboxRole) -> Folder? {
        get { folders[role.rawValue] }
        set { folders[role.rawValue] = newValue }
    }

    static func decode(_ json: String?) -> ICloudSyncState {
        json.flatMap { try? JSONDecoder().decode(ICloudSyncState.self, from: Data($0.utf8)) } ?? ICloudSyncState()
    }

    var encoded: String? {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// One iCloud account's long-lived command connection, kept open between
/// syncs so the 5-second check costs one round trip rather than a new TLS
/// connection and sign-in. Work that SELECTs a folder holds the connection
/// for its whole length (`run`), since a SELECT in between would change which
/// folder the next command acts on.
actor ICloudSession {
    static func shared(_ email: String) -> ICloudSession { Registry.shared.session(email.lowercased()) }

    private let email: String
    private var client: IMAPClient?
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// When each folder other than the Inbox was last checked, and when the
    /// deletion check last ran per folder.
    var lastChecked: [MailboxRole: Date] = [:]
    var lastDeletionCheck: [MailboxRole: Date] = [:]
    /// Sign-ins refused in a row. iCloud says nothing more specific than
    /// AUTHENTICATIONFAILED, so the password is only given up on after the
    /// second refusal, in case the first was a passing fault on Apple's side.
    private var refusals = 0

    private init(email: String) { self.email = email }

    /// Runs `body` with the connection to itself, connecting (or
    /// reconnecting) first. A failure closes the connection, so the next
    /// call starts on a fresh one.
    func run<T: Sendable>(_ body: @Sendable (IMAPClient) async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        let client = try await connected()
        do {
            let result = try await body(client)
            try await client.unselect()
            return result
        } catch {
            await client.disconnect()
            self.client = nil
            throw Self.translated(error)
        }
    }

    func disconnect() async {
        await client?.disconnect()
        client = nil
    }

    private func connected() async throws -> IMAPClient {
        if let client, await client.isConnected { return client }
        guard let credentials = ICloudCredentials.load(email) else {
            throw MailerError("\(email) is signed out. Sign in again from Settings.")
        }
        do {
            let fresh = try await credentials.openConnection(email: email)
            refusals = 0
            client = fresh
            return fresh
        } catch IMAPError.authFailed(let message) {
            refusals += 1
            if refusals >= 2 {
                // Revoked (an Apple Account password change revokes every
                // app-specific password) or deleted at account.apple.com.
                ICloudCredentials.delete(email)
                Log.warning("icloud \(email): password refused twice — signed out")
                throw MailerError("iCloud refused the app-specific password for \(email). Sign in again from Settings.")
            }
            throw IMAPError.authFailed(message)
        }
    }

    /// iCloud's "too many connections" and similar limits become the
    /// shared slow-down signal, so the account pauses rather than retrying
    /// every 5 seconds. Not `[UNAVAILABLE]`: iCloud answers a search it
    /// does not support that way too (measured 2026-11-28).
    private static func translated(_ error: Error) -> Error {
        guard case IMAPError.commandFailed(let m) = error else { return error }
        let upper = m.uppercased()
        if upper.contains("[LIMIT]") || upper.contains("TOO MANY") {
            return ProviderError.rateLimited(.icloud)
        }
        return error
    }

    private func acquire() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    func noteChecked(_ role: MailboxRole, at date: Date = Date()) { lastChecked[role] = date }
    func noteDeletionCheck(_ role: MailboxRole, at date: Date = Date()) { lastDeletionCheck[role] = date }

    private final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private var sessions: [String: ICloudSession] = [:]
        private let lock = NSLock()

        func session(_ email: String) -> ICloudSession {
            lock.lock()
            defer { lock.unlock() }
            if let s = sessions[email] { return s }
            let s = ICloudSession(email: email)
            sessions[email] = s
            return s
        }
    }
}
