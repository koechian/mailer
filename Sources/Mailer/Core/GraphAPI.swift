import Foundation

enum GraphError: Error, LocalizedError {
    case notFound
    /// The delta link is too old (Microsoft keeps them for a varying time);
    /// the folder must be enumerated again.
    case deltaExpired

    var errorDescription: String? {
        switch self {
        case .notFound: "That message is gone from Outlook."
        case .deltaExpired: "Outlook no longer has that change history."
        }
    }
}

/// Microsoft Graph's mail API for one account. Thin: requests in, decoded
/// JSON out.
///
/// * Every request asks for immutable IDs (`Prefer: IdType="ImmutableId"`):
///   ordinary IDs change when a message moves folder, immutable ones do not,
///   so the Mac's copy stays tied to the message after an archive.
/// * At most four requests per mailbox are in flight, across sync and the
///   person's own actions: Outlook's limit per app and mailbox
///   (learn.microsoft.com/graph/throttling-limits).
/// * A 429 waits out `Retry-After` when it is short, and pauses the account
///   otherwise.
struct GraphAPI: Sendable {
    let email: String

    // MARK: Wire types

    struct Flag: Codable, Sendable { var flagStatus: String? }

    /// The fields a list or a delta asks for: enough for state and
    /// conversation, no bodies.
    struct MessageSummary: Decodable, Sendable {
        let id: String
        let conversationId: String?
        let parentFolderId: String?
        let receivedDateTime: Date?
        let isRead: Bool?
        let flag: Flag?
        let categories: [String]?
        let inferenceClassification: String?
        /// Present on a delta entry for a message that left the folder.
        let removed: Removed?

        struct Removed: Decodable, Sendable { let reason: String? }

        enum CodingKeys: String, CodingKey {
            case id, conversationId, parentFolderId, receivedDateTime, isRead, flag, categories, inferenceClassification
            case removed = "@removed"
        }
    }

    struct Page<T: Decodable>: Decodable {
        let value: [T]
        let nextLink: String?
        let deltaLink: String?
        enum CodingKeys: String, CodingKey {
            case value
            case nextLink = "@odata.nextLink"
            case deltaLink = "@odata.deltaLink"
        }
    }

    struct Folder: Decodable, Sendable { let id: String; let displayName: String? }

    static let summaryFields = "id,conversationId,parentFolderId,receivedDateTime,isRead,flag,categories,inferenceClassification"

    // MARK: Calls

    func folder(_ wellKnownName: String) async throws -> Folder {
        try await get("me/mailFolders/\(wellKnownName)", ["$select": "id,displayName"])
    }

    /// The first page of a folder's change feed; follow `nextLink`, then keep
    /// `deltaLink` for next time.
    func delta(folderID: String) async throws -> Page<MessageSummary> {
        try await get("me/mailFolders/\(folderID)/messages/delta", ["$select": Self.summaryFields], maxPageSize: 200)
    }

    /// A page from a `nextLink` or `deltaLink`.
    func page<T: Decodable>(_ link: String) async throws -> Page<T> {
        guard let url = URL(string: link) else { throw MailerError("Outlook returned a broken link.") }
        return try await perform(URLRequest(url: url), maxPageSize: 200)
    }

    // MARK: Contacts

    /// A contact saved in Outlook.
    struct SavedContact: Decodable, Sendable {
        struct Address: Decodable, Sendable { let name: String?; let address: String? }
        let displayName: String?
        let emailAddresses: [Address]?
    }

    /// Someone the People API ranks as relevant: people you write to and
    /// hear from, saved or not.
    struct Person: Decodable, Sendable {
        struct Address: Decodable, Sendable { let address: String? }
        struct Kind: Decodable, Sendable { let `class`: String? }
        let displayName: String?
        let scoredEmailAddresses: [Address]?
        let personType: Kind?
    }

    /// The first page of the saved contacts; follow `nextLink` with `page`.
    func savedContacts(top: Int = 100) async throws -> Page<SavedContact> {
        try await get("me/contacts", ["$select": "displayName,emailAddresses", "$top": String(top)])
    }

    /// One page of the People API's list, most relevant first. It pages
    /// with `$skip`, not `nextLink`.
    func people(top: Int, skip: Int) async throws -> Page<Person> {
        try await get("me/people", ["$select": "displayName,scoredEmailAddresses,personType",
                                    "$top": String(top), "$skip": String(skip)])
    }

    /// A folder's messages received after `since` (all when nil), newest first.
    func messages(folderID: String, since: Date?, top: Int = 200) async throws -> Page<MessageSummary> {
        var query = ["$select": Self.summaryFields, "$top": "\(top)", "$orderby": "receivedDateTime desc"]
        if let since { query["$filter"] = "receivedDateTime ge \(Self.timestamp(since))" }
        return try await get("me/mailFolders/\(folderID)/messages", query)
    }

    /// Every message of a conversation, wherever it is filed.
    func conversation(_ conversationID: String) async throws -> Page<MessageSummary> {
        let escaped = conversationID.replacingOccurrences(of: "'", with: "''")
        return try await get("me/messages", ["$select": Self.summaryFields, "$filter": "conversationId eq '\(escaped)'", "$top": "100"])
    }

    /// Server-side KQL search across the mailbox.
    func search(query: String, top: Int = 40) async throws -> Page<MessageSummary> {
        let escaped = query.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var request = URLRequest(url: url("me/messages", [
            "$select": Self.summaryFields,
            "$search": "\"\(escaped)\"",
            "$top": "\(min(top, 100))"
        ]))
        request.timeoutInterval = 30
        request.setValue("eventual", forHTTPHeaderField: "ConsistencyLevel")
        return try await perform(request)
    }

    func summary(_ id: String) async throws -> MessageSummary {
        try await get("me/messages/\(id)", ["$select": Self.summaryFields])
    }

    /// The message as raw MIME, as it would be exported.
    func mime(_ id: String) async throws -> Data {
        var request = URLRequest(url: url("me/messages/\(id)/$value", [:]))
        request.timeoutInterval = 60
        return try await performRaw(request)
    }

    func update(_ id: String, isRead: Bool?, flagged: Bool?) async throws {
        struct Patch: Encodable { var isRead: Bool?; var flag: Flag? }
        let patch = Patch(isRead: isRead, flag: flagged.map { Flag(flagStatus: $0 ? "flagged" : "notFlagged") })
        _ = try await send("PATCH", "me/messages/\(id)", body: try JSONEncoder().encode(patch), contentType: "application/json")
    }

    /// Moves a message to a folder, by ID or well-known name (`archive`,
    /// `deleteditems`). Its immutable ID stays the same.
    func move(_ id: String, to destination: String) async throws {
        struct Move: Encodable { let destinationId: String }
        _ = try await send("POST", "me/messages/\(id)/move", body: try JSONEncoder().encode(Move(destinationId: destination)),
                           contentType: "application/json")
    }

    struct CreatedMessage: Decodable, Sendable {
        let id: String
        let conversationId: String?
    }

    struct DraftPayload: Encodable, Sendable {
        struct Recipient: Encodable, Sendable {
            struct EmailAddress: Encodable, Sendable { let address: String; let name: String? }
            let emailAddress: EmailAddress
        }
        struct Body: Encodable, Sendable { let contentType: String; let content: String }
        var subject: String?
        var body: Body?
        var toRecipients: [Recipient]?
        var ccRecipients: [Recipient]?
    }

    /// Sends a finished MIME message; Outlook saves it in Sent Items.
    func sendMIME(_ mime: Data) async throws {
        _ = try await send("POST", "me/sendMail", body: Data(mime.base64EncodedString().utf8), contentType: "text/plain")
    }

    func createDraft(_ payload: DraftPayload) async throws -> CreatedMessage {
        let data = try await send("POST", "me/messages", body: try JSONEncoder().encode(payload), contentType: "application/json")
        return try JSONDecoder().decode(CreatedMessage.self, from: data)
    }

    func createReplyDraft(to messageID: String, all: Bool) async throws -> CreatedMessage {
        let endpoint = all ? "me/messages/\(messageID)/createReplyAll" : "me/messages/\(messageID)/createReply"
        let data = try await send("POST", endpoint, body: Data("{}".utf8), contentType: "application/json")
        return try JSONDecoder().decode(CreatedMessage.self, from: data)
    }

    func updateDraft(_ id: String, _ payload: DraftPayload) async throws -> CreatedMessage {
        let data = try await send("PATCH", "me/messages/\(id)", body: try JSONEncoder().encode(payload), contentType: "application/json")
        return try JSONDecoder().decode(CreatedMessage.self, from: data)
    }

    func deleteMessage(_ id: String) async throws {
        var request = URLRequest(url: url("me/messages/\(id)", [:]))
        request.httpMethod = "DELETE"
        request.timeoutInterval = 30
        _ = try await performRaw(request)
    }

    // MARK: Plumbing

    private static func timestamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    private func url(_ path: String, _ query: [String: String]) -> URL {
        var c = URLComponents(url: Config.graphBase.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        return c.url!
    }

    private func get<T: Decodable>(_ path: String, _ query: [String: String] = [:], maxPageSize: Int? = nil) async throws -> T {
        var request = URLRequest(url: url(path, query))
        request.timeoutInterval = 30
        return try await perform(request, maxPageSize: maxPageSize)
    }

    @discardableResult
    private func send(_ method: String, _ path: String, body: Data, contentType: String) async throws -> Data {
        var request = URLRequest(url: url(path, [:]))
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await performRaw(request)
    }

    private func perform<T: Decodable>(_ request: URLRequest, maxPageSize: Int? = nil) async throws -> T {
        var request = request
        if let maxPageSize { request.addValue("odata.maxpagesize=\(maxPageSize)", forHTTPHeaderField: "Prefer") }
        let data = try await performRaw(request)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: data)
    }

    private func performRaw(_ base: URLRequest, attempt: Int = 0) async throws -> Data {
        var request = base
        request.addValue("IdType=\"ImmutableId\"", forHTTPHeaderField: "Prefer")
        let token = try await MicrosoftAuth.shared.accessToken(for: email)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await MicrosoftLimiter.shared(email).run {
            try await URLSession.shared.data(for: request)
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        switch status {
        case 200..<300:
            return data
        case 401 where attempt == 0:
            await MicrosoftAuth.shared.invalidate(email)
            return try await performRaw(base, attempt: 1)
        case 404:
            throw GraphError.notFound
        case 410:
            throw GraphError.deltaExpired
        case 400 where String(decoding: data, as: UTF8.self).contains("syncStateNotFound"):
            throw GraphError.deltaExpired
        case 429, 503:
            let wait = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? pow(2, Double(attempt))
            guard attempt < 3, wait <= 10 else { throw ProviderError.rateLimited(.microsoft) }
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            return try await performRaw(base, attempt: attempt + 1)
        case 500..<600 where attempt < 3:
            try await Task.sleep(nanoseconds: UInt64(pow(2, Double(attempt)) * 0.5 * 1_000_000_000))
            return try await performRaw(base, attempt: attempt + 1)
        default:
            let text = String(decoding: data, as: UTF8.self)
            throw MailerError("Outlook returned \(status) for \(base.url?.path ?? ""): \(text.prefix(200))")
        }
    }
}

/// Keeps an account to four Graph requests in flight at once.
actor MicrosoftLimiter {
    static func shared(_ email: String) -> MicrosoftLimiter { Registry.shared.limiter(email.lowercased()) }

    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let limit = 4

    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        if running >= limit { await withCheckedContinuation { waiting.append($0) } } else { running += 1 }
        defer {
            if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
        }
        return try await body()
    }

    private final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private var limiters: [String: MicrosoftLimiter] = [:]
        private let lock = NSLock()
        func limiter(_ email: String) -> MicrosoftLimiter {
            lock.lock()
            defer { lock.unlock() }
            if let l = limiters[email] { return l }
            let l = MicrosoftLimiter()
            limiters[email] = l
            return l
        }
    }
}
