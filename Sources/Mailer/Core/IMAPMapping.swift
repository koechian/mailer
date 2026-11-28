import Foundation

/// An IMAP message's address: its folder, the folder's UIDVALIDITY and its
/// UID. Stored as the message's provider ID, folder first, so that every
/// message of one folder shares a prefix (`Store.remoteIDs(account:prefix:)`).
/// The parts are joined by U+001F, which no mailbox name contains.
struct IMAPRemoteID: Hashable, Sendable {
    var folder: String
    var uidValidity: UInt32
    var uid: UInt32

    private static let separator = "\u{1F}"

    var encoded: String { Self.prefix(folder: folder, uidValidity: uidValidity) + "\(uid)" }

    /// What every message of one folder's provider ID starts with.
    static func prefix(folder: String, uidValidity: UInt32) -> String {
        folder + separator + "\(uidValidity)" + separator
    }

    init(folder: String, uidValidity: UInt32, uid: UInt32) {
        self.folder = folder
        self.uidValidity = uidValidity
        self.uid = uid
    }

    init?(encoded: String) {
        let parts = encoded.components(separatedBy: Self.separator)
        guard parts.count >= 3, let validity = UInt32(parts[parts.count - 2]), let uid = UInt32(parts[parts.count - 1]) else { return nil }
        self.init(folder: parts.dropLast(2).joined(separator: Self.separator), uidValidity: validity, uid: uid)
    }
}

/// IMAP's folders and flags and Mailer's neutral `MailState`, both ways.
///
/// An IMAP message is in exactly one folder, so it has exactly one role;
/// read and pinned are the `\Seen` and `\Flagged` flags.
enum IMAPMapping {

    /// Names to fall back on when a server does not mark its special folders
    /// (RFC 6154). iCloud's own names come first.
    private static let fallbackNames: [MailboxRole: [String]] = [
        .sent: ["Sent Messages", "Sent", "Sent Items", "Sent Mail"],
        .trash: ["Deleted Messages", "Trash", "Deleted Items", "Bin"],
        .spam: ["Junk", "Spam", "Junk E-mail", "Junk Email"],
        .drafts: ["Drafts"],
        .archive: ["Archive", "Archives"]
    ]

    private static let attributeRoles: [String: MailboxRole] = [
        "\\sent": .sent, "\\trash": .trash, "\\junk": .spam, "\\drafts": .drafts, "\\archive": .archive
    ]

    /// The folder that holds each role: marked by its attribute where the
    /// server marks it, otherwise found by its usual name. A role with no
    /// folder is left out (a new iCloud account has no Archive until mail is
    /// first archived).
    static func folders(_ mailboxes: [IMAPMailbox]) -> [MailboxRole: String] {
        let selectable = mailboxes.filter(\.selectable)
        var out: [MailboxRole: String] = [.inbox: "INBOX"]
        for mailbox in selectable {
            for attribute in mailbox.attributes {
                if let role = attributeRoles[attribute], out[role] == nil { out[role] = mailbox.name }
            }
        }
        for (role, names) in fallbackNames where out[role] == nil {
            let byName = Dictionary(selectable.map { ($0.name.lowercased(), $0.name) }, uniquingKeysWith: { first, _ in first })
            if let found = names.lazy.compactMap({ byName[$0.lowercased()] }).first { out[role] = found }
        }
        return out
    }

    static func state(flags: Set<String>, role: MailboxRole) -> MailState {
        MailState(roles: [role], isUnread: !flags.contains("\\seen"), isFlagged: flags.contains("\\flagged"), tags: [])
    }

    /// The one folder a state puts a message in. Trash, Spam and Drafts win
    /// over everything; a message taken out of the Inbox, and not into one
    /// of those or Sent, is archived.
    static func role(of state: MailState) -> MailboxRole {
        [.trash, .spam, .drafts, .inbox, .sent].first(where: state.roles.contains) ?? .archive
    }

    static func normalised(_ state: MailState) -> MailState {
        var s = state
        s.roles = [role(of: state)]
        return s
    }

    /// The flags to add and remove to go from one state to another.
    static func flagChanges(from old: MailState, to new: MailState) -> (add: [String], remove: [String]) {
        var add: [String] = [], remove: [String] = []
        if old.isUnread != new.isUnread {
            if new.isUnread { remove.append("\\Seen") } else { add.append("\\Seen") }
        }
        if old.isFlagged != new.isFlagged {
            if new.isFlagged { add.append("\\Flagged") } else { remove.append("\\Flagged") }
        }
        return (add, remove)
    }

    // MARK: Conversations

    /// The Message-IDs a message answers, nearest first: In-Reply-To, then
    /// References from the newest back to the conversation's first message.
    static func referencedMessageIDs(headers: [String: String]) -> [String] {
        let replyTo = messageIDs(in: headers["in-reply-to"] ?? "")
        let references = messageIDs(in: headers["references"] ?? "").reversed()
        var seen = Set<String>()
        return (replyTo + references).filter { seen.insert($0).inserted }
    }

    /// The conversation a message starts when none of the mail it answers is
    /// on the Mac: the first message of References (the conversation's
    /// root), else what it replies to, else itself.
    static func rootThreadID(headers: [String: String], fallback: String) -> String {
        messageIDs(in: headers["references"] ?? "").first
            ?? messageIDs(in: headers["in-reply-to"] ?? "").first
            ?? messageIDs(in: headers["message-id"] ?? "").first
            ?? fallback
    }

    /// `<a@x> <b@y>` → `["<a@x>", "<b@y>"]`.
    static func messageIDs(in field: String) -> [String] {
        var out: [String] = []
        var current: String?
        for ch in field {
            if ch == "<" { current = "<" }
            else if ch == ">", let c = current { out.append(c + ">"); current = nil }
            else if current != nil, !ch.isWhitespace { current?.append(ch) }
        }
        return out
    }

    /// IMAP SEARCH's date form: `1-Nov-2026`.
    static func searchDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "d-MMM-yyyy"
        return f.string(from: date)
    }
}
