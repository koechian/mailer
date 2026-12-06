import Foundation

/// A message being written. Built into RFC 822 and sent through the Gmail API
/// from whichever "Send mail as" address was picked, so mail sent as
/// an alias like hello@yourdomain.com goes out exactly as it does from Gmail on the web.
struct Draft: Equatable, Identifiable, Sendable {
    var id = UUID()
    var account: String
    var from: SendAs
    var to: String = ""
    var cc: String = ""
    var subject: String = ""
    var body: String = ""
    var threadID: String?
    var inReplyTo: String?
    var references: String?
    var attachments: [URL] = []
    var messageToken = UUID().uuidString.lowercased()
    /// Local store ID when this draft has already been saved in Drafts.
    var savedMessageID: String? = nil
    /// Provider draft resource ID when distinct from the message ID (Gmail).
    var remoteDraftID: String? = nil

    /// Set here rather than left to the server, so a provider can find the
    /// sent copy again (iCloud may or may not file one in Sent itself). On
    /// the sending address's domain, as mail clients do.
    var messageID: String {
        let domain = from.email.split(separator: "@").last.map(String.init) ?? "mailer.local"
        return "<\(messageToken)@\(domain)>"
    }

    var recipients: [String] { Self.split(to) + Self.split(cc) }
    var isSendable: Bool { !Self.split(to).isEmpty }

    static func split(_ field: String) -> [String] {
        field.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: Replies

    static func reply(to m: Message, all: Bool, account: Account, includeQuoted: Bool = true) -> Draft {
        let me = Set(account.sendAs.map(\.email) + [account.email])
        // Reply from the address the mail was sent to, when it is one of ours.
        let from = account.sendAs.first { a in (m.to + m.cc).contains { $0.lowercased().contains(a.email) } }
            ?? account.sendAs.first ?? SendAs(email: account.email, name: account.name ?? "", isDefault: true)
        var to = [m.replyTo ?? m.fromEmail]
        if m.isSent { to = m.to }
        var cc: [String] = []
        if all {
            cc = (m.to + m.cc).filter { addr in !me.contains { addr.lowercased().contains($0) } && !to.contains(addr) }
        }
        let subject = m.subject.lowercased().hasPrefix("re:") ? m.subject : "Re: \(m.subject)"
        let body = includeQuoted ? "\n\n" + quote(m) : ""
        return Draft(account: account.email, from: from, to: to.joined(separator: ", "), cc: cc.joined(separator: ", "),
                     subject: subject, body: body, threadID: m.threadID,
                     inReplyTo: m.messageIDHeader,
                     references: [m.references, m.messageIDHeader].compactMap { $0 }.joined(separator: " "))
    }

    /// Reopens a saved message in Drafts as an editable `Draft`.
    static func fromDraftMessage(_ m: Message, account: Account, remoteDraftID: String? = nil) -> Draft {
        let from = account.sendAs.first { $0.email.caseInsensitiveCompare(m.fromEmail) == .orderedSame }
            ?? account.sendAs.first
            ?? SendAs(email: account.email, name: account.name ?? "", isDefault: true)
        let body = m.bodyText.isEmpty ? (m.bodyHTML.map { MailMarkdown.convert($0, keepSignature: true) } ?? "") : m.bodyText
        let refs = m.references?.trimmingCharacters(in: .whitespacesAndNewlines)
        let inReplyTo = refs?.split(whereSeparator: \.isWhitespace).last.map(String.init)
        return Draft(account: account.email, from: from,
                     to: m.to.joined(separator: ", "), cc: m.cc.joined(separator: ", "),
                     subject: m.subject, body: body,
                     threadID: m.threadID.isEmpty ? nil : m.threadID,
                     inReplyTo: inReplyTo,
                     references: (refs?.isEmpty == false) ? refs : nil,
                     savedMessageID: m.id,
                     remoteDraftID: remoteDraftID)
    }

    static func forward(_ m: Message, account: Account) -> Draft {
        let from = account.sendAs.first ?? SendAs(email: account.email, name: account.name ?? "", isDefault: true)
        let header = """
        ---------- Forwarded message ---------
        From: \(m.fromName) <\(m.fromEmail)>
        Date: \(m.date.formatted(date: .abbreviated, time: .shortened))
        Subject: \(m.subject)
        To: \(m.to.joined(separator: ", "))
        """
        let subject = m.subject.lowercased().hasPrefix("fwd:") ? m.subject : "Fwd: \(m.subject)"
        return Draft(account: account.email, from: from, subject: subject, body: "\n\n\(header)\n\n\(m.bodyText)")
    }

    private static func quote(_ m: Message) -> String {
        let when = m.date.formatted(date: .abbreviated, time: .shortened)
        let quoted = m.bodyText.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        return "On \(when), \(m.senderLabel) <\(m.fromEmail)> wrote:\n\(quoted)"
    }

    // MARK: RFC 822

    func mime(date: Date = Date()) throws -> Data {
        let boundary = "mailer-" + UUID().uuidString
        var lines: [String] = []
        let fromHeader = from.name.isEmpty ? from.email : "\(Self.encodeWord(from.name)) <\(from.email)>"
        lines.append("From: \(fromHeader)")
        lines.append("To: \(Self.headerAddresses(to))")
        if !Self.split(cc).isEmpty { lines.append("Cc: \(Self.headerAddresses(cc))") }
        lines.append("Subject: \(Self.encodeWord(subject))")
        lines.append("Date: \(Self.rfc2822(date))")
        lines.append("Message-ID: \(messageID)")
        lines.append("MIME-Version: 1.0")
        if let inReplyTo { lines.append("In-Reply-To: \(inReplyTo)") }
        if let references, !references.isEmpty { lines.append("References: \(references)") }

        let altBoundary = "mailer-alt-" + UUID().uuidString
        let text = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        let html = ComposeMarkdown.html(body).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        let textPart = "Content-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
            + Data(text.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        let htmlPart = "Content-Type: text/html; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
            + Data(html.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])

        let alternativeBody = [
            "--\(altBoundary)",
            textPart,
            "--\(altBoundary)",
            htmlPart,
            "--\(altBoundary)--"
        ].joined(separator: "\r\n")

        if attachments.isEmpty {
            lines.append("Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"")
            lines.append("")
            lines.append(alternativeBody)
            return Data(lines.joined(separator: "\r\n").utf8)
        }

        lines.append("Content-Type: multipart/mixed; boundary=\"\(boundary)\"")
        lines.append("")
        lines.append("--\(boundary)")
        lines.append("Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"")
        lines.append("")
        lines.append(alternativeBody)
        for url in attachments {
            let data = try Data(contentsOf: url)
            let name = url.lastPathComponent
            lines.append("--\(boundary)")
            lines.append("Content-Type: application/octet-stream; name=\"\(name)\"")
            lines.append("Content-Disposition: attachment; filename=\"\(name)\"")
            lines.append("Content-Transfer-Encoding: base64")
            lines.append("")
            lines.append(data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]))
        }
        lines.append("--\(boundary)--")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    /// RFC 2047 for anything outside plain ASCII.
    /// A To or Cc field as its header carries it (`headerAddress` for each
    /// recipient).
    static func headerAddresses(_ field: String) -> String {
        split(field).map(headerAddress).joined(separator: ", ")
    }

    /// One recipient for a header: the address alone, or `name <address>`
    /// with the name encoded when it is not ASCII and quoted when it holds
    /// punctuation that address syntax reserves (`Rico O.`).
    static func headerAddress(_ raw: String) -> String {
        let (name, email) = MessageParser.splitAddress(raw)
        guard !name.isEmpty else { return email }
        if name.unicodeScalars.contains(where: { !$0.isASCII }) { return "\(encodeWord(name)) <\(email)>" }
        guard name.rangeOfCharacter(from: headerSpecials) != nil else { return "\(name) <\(email)>" }
        let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\" <\(email)>"
    }

    /// RFC 5322's specials: a display name holding one must be quoted.
    private static let headerSpecials = CharacterSet(charactersIn: "()<>[]:;@\\,.\"")

    static func encodeWord(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: { !$0.isASCII }) else { return s }
        return "=?UTF-8?B?\(Data(s.utf8).base64EncodedString())?="
    }

    static func rfc2822(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return f.string(from: d)
    }
}
