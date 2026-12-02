import Foundation

/// Policy enforced on every MCP call, controlled from Settings → MCP Server.
struct MCPPolicy: Equatable, Sendable {
    var allowDrafts: Bool = true
    /// Lowercased account addresses permitted for MCP access; nil allows all connected accounts.
    var allowedAccounts: Set<String>? = nil

    func allows(account: String) -> Bool {
        guard let allowedAccounts else { return true }
        return allowedAccounts.contains(account.lowercased())
    }
}

/// Dependencies of `MCPService`, injectable so tests run against a temporary
/// `Store` without touching the user's mailbox or network.
struct MCPBackend: Sendable {
    var store: Store
    var serverVersion: String
    var policy: @Sendable () async -> MCPPolicy
    var accountLabel: @Sendable (String) async -> String
    var completeThread: @Sendable (String, String) async -> Void
    var saveDraft: @Sendable (Draft, String?) async throws -> Message
    var notifyDraftReady: @Sendable (Message) async -> Void

    @MainActor
    static func live(model: AppModel, prefs: Preferences) -> MCPBackend {
        MCPBackend(
            store: model.store,
            serverVersion: Updates.currentVersion,
            policy: {
                await MainActor.run {
                    let disabled = prefs.mcpDisabledAccounts
                    let allowed: Set<String>?
                    if disabled.isEmpty {
                        allowed = nil
                    } else {
                        let all = model.store.accounts().map { $0.email.lowercased() }
                        allowed = Set(all).subtracting(disabled)
                    }
                    return MCPPolicy(allowDrafts: prefs.mcpAllowDrafts, allowedAccounts: allowed)
                }
            },
            accountLabel: { email in
                await MainActor.run { prefs.accountLabel(for: email) }
            },
            completeThread: { threadID, account in
                await SyncEngine.shared.completeThread(threadID, email: account)
            },
            saveDraft: { draft, replyToRemoteID in
                try await model.saveDraft(draft, replyToRemoteID: replyToRemoteID)
            },
            notifyDraftReady: { message in
                await MainActor.run {
                    model.notifyExternalDraft(message)
                }
            }
        )
    }
}

/// Handles MCP JSON-RPC requests (`initialize`, `ping`, `tools/list`, `tools/call`).
///
/// Design boundaries:
/// * **Read tools** use the local SQLite store and `ThreadExport` so thread bodies
///   are stripped of hidden prompt-injection HTML, quoted history and signatures.
/// * **Write tools** only create or update drafts — never send, trash or delete mail.
struct MCPService: Sendable {
    let backend: MCPBackend

    /// Processes one JSON-RPC request body. Returns `nil` for notifications
    /// (requests without an `id`), which Streamable HTTP answers with 202 Accepted.
    func handle(data: Data) async -> JSONRPCResponse? {
        let request: JSONRPCRequest
        do {
            request = try JSONDecoder().decode(JSONRPCRequest.self, from: data)
        } catch {
            return .fail(id: .null, code: JSONRPCError.parseError, message: "Invalid JSON-RPC payload: \(error.localizedDescription)")
        }
        guard request.jsonrpc == "2.0" else {
            return .fail(id: request.id ?? .null, code: JSONRPCError.invalidRequest, message: "Only JSON-RPC 2.0 is supported.")
        }
        // Notifications have no id and expect no JSON-RPC response body.
        guard let id = request.id else { return nil }

        switch request.method {
        case "initialize":
            let requested = request.params?["protocolVersion"]?.stringValue
            let version = MCPProtocol.negotiateVersion(requested)
            return .ok(id: id, result: .object([
                "protocolVersion": .string(version),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)])
                ]),
                "serverInfo": .object([
                    "name": .string("mailer"),
                    "version": .string(backend.serverVersion)
                ]),
                "instructions": .string(
                    "Local Mailer MCP server. Read threads in AI-safe Markdown (hidden text and quoted replies stripped) and draft replies in Mailer's Drafts folder. Never sends mail automatically."
                )
            ]))

        case "ping":
            return .ok(id: id, result: .object([:]))

        case "tools/list":
            return .ok(id: id, result: .object([
                "tools": .array(Self.toolDefinitions.map(\.json))
            ]))

        case "tools/call":
            guard let name = request.params?["name"]?.stringValue else {
                return .fail(id: id, code: JSONRPCError.invalidParams, message: "Missing required parameter 'name'.")
            }
            let args = request.params?["arguments"] ?? .object([:])
            let result = await callTool(name: name, arguments: args)
            return .ok(id: id, result: result.jsonValue)

        default:
            return .fail(id: id, code: JSONRPCError.methodNotFound, message: "Unknown method '\(request.method)'.")
        }
    }

    // MARK: Tool registry

    static let toolDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "list_accounts",
            description: "List connected email accounts accessible to MCP, including custom account labels, providers, and send-as aliases.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:])
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "list_threads",
            description: "List recent email threads in a mailbox (inbox, other, pinned, sent, drafts, archive), newest first.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "mailbox": .object([
                        "type": .string("string"),
                        "enum": .array(["inbox", "other", "pinned", "sent", "drafts", "archive"].map(JSONValue.string)),
                        "description": .string("Mailbox to list. Defaults to 'inbox'.")
                    ]),
                    "account": .object([
                        "type": .string("string"),
                        "description": .string("Optional account email or custom account label to filter by.")
                    ]),
                    "unread_only": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, return only threads with unread messages.")
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum threads to return (1–100, default 25).")
                    ])
                ])
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "search_threads",
            description: "Full-text and structured search across local mail (subject, sender, recipients, attachments, and body). Supports extensions (.pdf, .aar), filename:, ext:, has:attachment, from:, to:, subject:, in:, is:, and date filters. Fast and offline.",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("query")]),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Search query (terms, quoted phrases, extensions like .aar/.pdf, or operators like from:, to:, filename:, has:attachment).")
                    ]),
                    "account": .object([
                        "type": .string("string"),
                        "description": .string("Optional account email or custom account label.")
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum threads to return (1–100, default 20).")
                    ])
                ])
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "get_thread",
            description: "Read an entire email thread in clean, AI-safe Markdown (each message once, oldest first, with hidden text, quoted replies, signatures and tracking parameters removed).",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("thread_id")]),
                "properties": .object([
                    "thread_id": .object([
                        "type": .string("string"),
                        "description": .string("The thread ID from list_threads, search_threads, or an Export for AI Markdown file.")
                    ]),
                    "account": .object([
                        "type": .string("string"),
                        "description": .string("Optional account email or label. Required only if the same thread_id exists in multiple accounts.")
                    ]),
                    "include_addresses": .object([
                        "type": .string("boolean"),
                        "description": .string("Include full email addresses alongside names (default false).")
                    ]),
                    "keep_signatures": .object([
                        "type": .string("boolean"),
                        "description": .string("Keep email signatures instead of stripping them (default false).")
                    ]),
                    "complete_thread": .object([
                        "type": .string("boolean"),
                        "description": .string("Fetch any missing older messages in the thread from the mail provider before rendering (default false).")
                    ])
                ])
            ]),
            annotations: .init(readOnlyHint: true, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "draft_reply",
            description: "Save a properly threaded reply draft to an existing email thread in the account's Drafts folder (never sends automatically). Mailer notifies the user to review and send.",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("thread_id"), .string("body")]),
                "properties": .object([
                    "thread_id": .object([
                        "type": .string("string"),
                        "description": .string("The thread ID to reply to.")
                    ]),
                    "body": .object([
                        "type": .string("string"),
                        "description": .string("Plain-text body of the reply.")
                    ]),
                    "account": .object([
                        "type": .string("string"),
                        "description": .string("Optional account email or custom label.")
                    ]),
                    "reply_all": .object([
                        "type": .string("boolean"),
                        "description": .string("Include all other recipients in Cc (default false).")
                    ]),
                    "include_quoted": .object([
                        "type": .string("boolean"),
                        "description": .string("Append the quoted message being replied to beneath the body (default true).")
                    ]),
                    "to": .object([
                        "type": .string("string"),
                        "description": .string("Optional comma-separated override for To recipients.")
                    ]),
                    "cc": .object([
                        "type": .string("string"),
                        "description": .string("Optional comma-separated override for Cc recipients.")
                    ]),
                    "from": .object([
                        "type": .string("string"),
                        "description": .string("Optional send-as alias email configured on this account.")
                    ]),
                    "subject": .object([
                        "type": .string("string"),
                        "description": .string("Optional subject override.")
                    ])
                ])
            ]),
            annotations: .init(readOnlyHint: false, destructiveHint: false)
        ),
        MCPToolDefinition(
            name: "create_draft",
            description: "Create a new standalone email draft in the account's Drafts folder (never sends automatically).",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("to"), .string("subject"), .string("body")]),
                "properties": .object([
                    "to": .object([
                        "type": .string("string"),
                        "description": .string("Comma-separated recipient email addresses.")
                    ]),
                    "subject": .object([
                        "type": .string("string"),
                        "description": .string("Email subject line.")
                    ]),
                    "body": .object([
                        "type": .string("string"),
                        "description": .string("Plain-text body of the email.")
                    ]),
                    "cc": .object([
                        "type": .string("string"),
                        "description": .string("Optional comma-separated Cc recipients.")
                    ]),
                    "account": .object([
                        "type": .string("string"),
                        "description": .string("Account email or label. Optional if only one account is connected.")
                    ]),
                    "from": .object([
                        "type": .string("string"),
                        "description": .string("Optional send-as alias email configured on this account.")
                    ])
                ])
            ]),
            annotations: .init(readOnlyHint: false, destructiveHint: false)
        ),
        MCPToolDefinition(
            name: "update_draft",
            description: "Revise an existing draft in place by its draft_id (without creating a duplicate draft).",
            inputSchema: .object([
                "type": .string("object"),
                "required": .array([.string("draft_id")]),
                "properties": .object([
                    "draft_id": .object([
                        "type": .string("string"),
                        "description": .string("The draft_id returned by draft_reply, create_draft, or list_threads(mailbox: 'drafts').")
                    ]),
                    "body": .object([
                        "type": .string("string"),
                        "description": .string("Updated plain-text body.")
                    ]),
                    "subject": .object([
                        "type": .string("string"),
                        "description": .string("Updated subject line.")
                    ]),
                    "to": .object([
                        "type": .string("string"),
                        "description": .string("Updated comma-separated To recipients.")
                    ]),
                    "cc": .object([
                        "type": .string("string"),
                        "description": .string("Updated comma-separated Cc recipients.")
                    ])
                ])
            ]),
            annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true)
        )
    ]

    // MARK: Dispatch

    func callTool(name: String, arguments: JSONValue) async -> MCPToolResult {
        switch name {
        case "list_accounts": return await listAccounts()
        case "list_threads": return await listThreads(arguments)
        case "search_threads": return await searchThreads(arguments)
        case "get_thread": return await getThread(arguments)
        case "draft_reply": return await draftReply(arguments)
        case "create_draft": return await createDraft(arguments)
        case "update_draft": return await updateDraft(arguments)
        default: return .error("Unknown tool '\(name)'.")
        }
    }

    // MARK: Read tools

    private func listAccounts() async -> MCPToolResult {
        let policy = await backend.policy()
        let accounts = backend.store.accounts().filter { policy.allows(account: $0.email) }
        var items: [JSONValue] = []
        for a in accounts {
            let label = await backend.accountLabel(a.email)
            let aliases = a.sendAs.map { s in
                JSONValue.object([
                    "email": .string(s.email),
                    "name": .string(s.name),
                    "is_default": .bool(s.isDefault)
                ])
            }
            items.append(.object([
                "email": .string(a.email),
                "label": .string(label),
                "name": a.name.map(JSONValue.string) ?? .null,
                "provider": .string(a.provider.rawValue),
                "send_as": .array(aliases)
            ]))
        }
        return .json(.object(["accounts": .array(items)]))
    }

    private func listThreads(_ args: JSONValue) async -> MCPToolResult {
        let policy = await backend.policy()
        let mailboxName = args["mailbox"]?.stringValue?.lowercased() ?? "inbox"
        guard let mailbox = Mailbox(rawValue: mailboxName), mailbox != .trash, mailbox != .spam else {
            return .error("Unsupported mailbox '\(mailboxName)'. Use one of: inbox, other, pinned, sent, drafts, archive.")
        }
        let accountFilter: String?
        if let requested = args["account"]?.stringValue, !requested.isEmpty {
            guard let resolved = await resolveAccount(requested, policy: policy) else {
                return .error("Account '\(requested)' was not found or is disabled for MCP.")
            }
            accountFilter = resolved.email
        } else {
            accountFilter = nil
        }
        let unreadOnly = args["unread_only"]?.boolValue ?? false
        let limit = max(1, min(100, args["limit"]?.intValue ?? 25))

        var messages = backend.store.messages(in: mailbox, account: accountFilter, limit: max(limit * 4, 200))
            .filter { policy.allows(account: $0.account) }
        if unreadOnly { messages = messages.filter(\.isUnread) }

        let grouped = Self.foldThreads(messages, limit: limit)
        return .json(.object([
            "mailbox": .string(mailbox.rawValue),
            "threads": .array(grouped.map { Self.threadSummary($0, includeDraftID: mailbox == .drafts) })
        ]))
    }

    private func searchThreads(_ args: JSONValue) async -> MCPToolResult {
        guard let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return .error("Missing required parameter 'query'.")
        }
        let policy = await backend.policy()
        let accountFilter: String?
        if let requested = args["account"]?.stringValue, !requested.isEmpty {
            guard let resolved = await resolveAccount(requested, policy: policy) else {
                return .error("Account '\(requested)' was not found or is disabled for MCP.")
            }
            accountFilter = resolved.email
        } else {
            accountFilter = nil
        }
        let limit = max(1, min(100, args["limit"]?.intValue ?? 20))

        let matches = backend.store.search(query, account: accountFilter, limit: max(limit * 4, 100))
            .filter { policy.allows(account: $0.account) }
        let grouped = Self.foldThreads(matches, limit: limit)
        return .json(.object([
            "query": .string(query),
            "threads": .array(grouped.map { Self.threadSummary($0, includeDraftID: false) })
        ]))
    }

    private func getThread(_ args: JSONValue) async -> MCPToolResult {
        guard let threadID = args["thread_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !threadID.isEmpty else {
            return .error("Missing required parameter 'thread_id'.")
        }
        let policy = await backend.policy()
        let account: Account
        switch await resolveAccountForThread(threadID: threadID, requestedAccount: args["account"]?.stringValue, policy: policy) {
        case .success(let acc): account = acc
        case .failure(let err): return .error(err.message)
        }

        if args["complete_thread"]?.boolValue == true {
            await backend.completeThread(threadID, account.email)
        }

        let messages = backend.store.thread(threadID, account: account.email)
        guard !messages.isEmpty else {
            return .error("No messages found for thread '\(threadID)' in \(account.email).")
        }

        let accounts = backend.store.accounts()
        let me = Set(accounts.flatMap { [$0.email] + $0.sendAs.map(\.email) }.map { $0.lowercased() })
        var exporter = ThreadExport(thread: messages, me: me)
        exporter.options.includeImages = false
        exporter.options.includeAddresses = args["include_addresses"]?.boolValue ?? false
        exporter.options.keepSignatures = args["keep_signatures"]?.boolValue ?? false

        let markdown = exporter.markdown(includedImages: [])
        let existingDrafts = backend.store.drafts(forThread: threadID, account: account.email)

        var headerLines = [
            "<!-- mailer-thread account=\"\(account.email)\" thread_id=\"\(threadID)\" messages=\"\(messages.count)\" -->"
        ]
        if !existingDrafts.isEmpty {
            let ids = existingDrafts.map(\.id).joined(separator: ", ")
            headerLines.append("> Existing draft(s) on this thread: `\(ids)` (use `update_draft` to revise in place)")
            headerLines.append("")
        }
        return MCPToolResult(text: headerLines.joined(separator: "\n") + "\n" + markdown)
    }

    // MARK: Write tools (Drafts only — never sends)

    private func draftReply(_ args: JSONValue) async -> MCPToolResult {
        let policy = await backend.policy()
        guard policy.allowDrafts else {
            return .error("Creating drafts via MCP is turned off in Mailer Settings → MCP Server.")
        }
        guard let threadID = args["thread_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !threadID.isEmpty else {
            return .error("Missing required parameter 'thread_id'.")
        }
        guard let body = args["body"]?.stringValue, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error("Missing required parameter 'body'.")
        }

        let account: Account
        switch await resolveAccountForThread(threadID: threadID, requestedAccount: args["account"]?.stringValue, policy: policy) {
        case .success(let acc): account = acc
        case .failure(let err): return .error(err.message)
        }

        let messages = backend.store.thread(threadID, account: account.email)
        guard !messages.isEmpty else {
            return .error("No messages found for thread '\(threadID)' in \(account.email).")
        }

        let own = Set(([account.email] + account.sendAs.map(\.email)).map { $0.lowercased() })
        let target = messages.last(where: { !own.contains($0.fromEmail.lowercased()) }) ?? messages.last!

        let replyAll = args["reply_all"]?.boolValue ?? false
        let includeQuoted = args["include_quoted"]?.boolValue ?? true
        var draft = Draft.reply(to: target, all: replyAll, account: account, includeQuoted: includeQuoted)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.body = includeQuoted ? trimmedBody + draft.body : trimmedBody

        if let to = args["to"]?.stringValue { draft.to = to }
        if let cc = args["cc"]?.stringValue { draft.cc = cc }
        if let subject = args["subject"]?.stringValue, !subject.isEmpty { draft.subject = subject }
        if let from = args["from"]?.stringValue, !from.isEmpty {
            guard let alias = resolveSendAs(from, account: account) else {
                return .error("Address '\(from)' is not configured as a send-as alias for \(account.email).")
            }
            draft.from = alias
        }

        do {
            let saved = try await backend.saveDraft(draft, backend.store.remoteID(for: target.id))
            await backend.notifyDraftReady(saved)
            return .json(Self.draftResponse(saved, status: "saved_to_drafts"))
        } catch {
            return .error("Couldn't save reply draft: \(error.localizedDescription)")
        }
    }

    private func createDraft(_ args: JSONValue) async -> MCPToolResult {
        let policy = await backend.policy()
        guard policy.allowDrafts else {
            return .error("Creating drafts via MCP is turned off in Mailer Settings → MCP Server.")
        }
        guard let to = args["to"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !to.isEmpty else {
            return .error("Missing required parameter 'to'.")
        }
        guard let subject = args["subject"]?.stringValue else {
            return .error("Missing required parameter 'subject'.")
        }
        guard let body = args["body"]?.stringValue else {
            return .error("Missing required parameter 'body'.")
        }

        let allowed = backend.store.accounts().filter { policy.allows(account: $0.email) }
        let account: Account
        if let requested = args["account"]?.stringValue, !requested.isEmpty {
            guard let resolved = await resolveAccount(requested, policy: policy) else {
                return .error("Account '\(requested)' was not found or is disabled for MCP.")
            }
            account = resolved
        } else if allowed.count == 1, let only = allowed.first {
            account = only
        } else if allowed.isEmpty {
            return .error("No email accounts are enabled for MCP.")
        } else {
            let names = allowed.map(\.email).joined(separator: ", ")
            return .error("Multiple accounts are connected (\(names)). Specify 'account'.")
        }

        let from: SendAs
        if let requestedFrom = args["from"]?.stringValue, !requestedFrom.isEmpty {
            guard let alias = resolveSendAs(requestedFrom, account: account) else {
                return .error("Address '\(requestedFrom)' is not configured as a send-as alias for \(account.email).")
            }
            from = alias
        } else {
            from = account.sendAs.first ?? SendAs(email: account.email, name: account.name ?? "", isDefault: true)
        }

        let draft = Draft(
            account: account.email,
            from: from,
            to: to,
            cc: args["cc"]?.stringValue ?? "",
            subject: subject,
            body: body
        )

        do {
            let saved = try await backend.saveDraft(draft, nil)
            await backend.notifyDraftReady(saved)
            return .json(Self.draftResponse(saved, status: "saved_to_drafts"))
        } catch {
            return .error("Couldn't create draft: \(error.localizedDescription)")
        }
    }

    private func updateDraft(_ args: JSONValue) async -> MCPToolResult {
        let policy = await backend.policy()
        guard policy.allowDrafts else {
            return .error("Creating drafts via MCP is turned off in Mailer Settings → MCP Server.")
        }
        guard let draftID = args["draft_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !draftID.isEmpty else {
            return .error("Missing required parameter 'draft_id'.")
        }
        guard let existing = backend.store.message(draftID), existing.state.roles.contains(.drafts) else {
            return .error("Draft '\(draftID)' was not found.")
        }
        guard policy.allows(account: existing.account) else {
            return .error("Access to \(existing.account) is disabled in Mailer Settings → MCP Server.")
        }
        let account = backend.store.accounts().first { $0.email == existing.account } ?? Account(email: existing.account)
        var draft = Draft.fromDraftMessage(existing, account: account, remoteDraftID: backend.store.remoteDraftID(for: existing.id))
        if let body = args["body"]?.stringValue { draft.body = body }
        if let subject = args["subject"]?.stringValue { draft.subject = subject }
        if let to = args["to"]?.stringValue { draft.to = to }
        if let cc = args["cc"]?.stringValue { draft.cc = cc }

        do {
            let saved = try await backend.saveDraft(draft, nil)
            await backend.notifyDraftReady(saved)
            return .json(Self.draftResponse(saved, status: "updated_draft"))
        } catch {
            return .error("Couldn't update draft: \(error.localizedDescription)")
        }
    }

    // MARK: Helpers

    private struct LookupError: Error { let message: String }

    private func resolveAccount(_ raw: String, policy: MCPPolicy) async -> Account? {
        let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = backend.store.accounts().filter { policy.allows(account: $0.email) }
        if let exact = allowed.first(where: { $0.email.lowercased() == needle }) { return exact }
        for acc in allowed {
            if (await backend.accountLabel(acc.email)).lowercased() == needle { return acc }
        }
        return nil
    }

    private func resolveAccountForThread(threadID: String, requestedAccount: String?, policy: MCPPolicy) async -> Result<Account, LookupError> {
        if let requested = requestedAccount?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
            guard let acc = await resolveAccount(requested, policy: policy) else {
                return .failure(LookupError(message: "Account '\(requested)' was not found or is disabled for MCP."))
            }
            return .success(acc)
        }
        let holders = backend.store.accounts(holdingThread: threadID)
        let allowedHolders = holders.filter { policy.allows(account: $0) }
        if allowedHolders.count == 1, let email = allowedHolders.first,
           let acc = backend.store.accounts().first(where: { $0.email == email }) {
            return .success(acc)
        }
        if allowedHolders.count > 1 {
            return .failure(LookupError(message: "Thread '\(threadID)' exists in multiple accounts (\(allowedHolders.joined(separator: ", "))). Specify 'account'."))
        }
        if !holders.isEmpty {
            return .failure(LookupError(message: "Access to that thread's account is disabled in Mailer Settings → MCP Server."))
        }
        return .failure(LookupError(message: "Thread '\(threadID)' was not found in Mailer's local store."))
    }

    private func resolveSendAs(_ email: String, account: Account) -> SendAs? {
        let lower = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let match = account.sendAs.first(where: { $0.email.lowercased() == lower }) { return match }
        if account.email.lowercased() == lower {
            return SendAs(email: account.email, name: account.name ?? "", isDefault: true)
        }
        return nil
    }

    private struct FoldedThread {
        let newest: Message
        let count: Int
        let unread: Bool
        let hasAttachments: Bool
    }

    private static func foldThreads(_ messages: [Message], limit: Int) -> [FoldedThread] {
        var order: [String] = []
        var groups: [String: [Message]] = [:]
        for m in messages {
            let key = "\(m.account):\(m.threadID)"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(m)
        }
        return order.prefix(limit).compactMap { key in
            guard let list = groups[key], let newest = list.max(by: { $0.date < $1.date }) else { return nil }
            return FoldedThread(newest: newest, count: list.count,
                                unread: list.contains(where: \.isUnread),
                                hasAttachments: list.contains { !$0.attachments.isEmpty })
        }
    }

    private static func isoDate(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    private static func threadSummary(_ t: FoldedThread, includeDraftID: Bool) -> JSONValue {
        let m = t.newest
        var obj: [String: JSONValue] = [
            "thread_id": .string(m.threadID),
            "account": .string(m.account),
            "subject": .string(m.subject),
            "from": .string(m.fromName.isEmpty ? m.fromEmail : "\(m.fromName) <\(m.fromEmail)>"),
            "date": .string(isoDate(m.date)),
            "message_count": .int(t.count),
            "unread": .bool(t.unread),
            "has_attachments": .bool(t.hasAttachments),
            "snippet": .string(m.snippet)
        ]
        if includeDraftID { obj["draft_id"] = .string(m.id) }
        return .object(obj)
    }

    private static func draftResponse(_ saved: Message, status: String) -> JSONValue {
        .object([
            "status": .string(status),
            "sent": .bool(false),
            "draft_id": .string(saved.id),
            "thread_id": .string(saved.threadID),
            "account": .string(saved.account),
            "to": .array(saved.to.map(JSONValue.string)),
            "cc": .array(saved.cc.map(JSONValue.string)),
            "subject": .string(saved.subject),
            "note": .string("Saved to Drafts for review in Mailer. Drafts are never sent automatically.")
        ])
    }
}
