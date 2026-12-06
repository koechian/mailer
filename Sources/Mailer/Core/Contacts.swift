import Foundation

/// Someone an account can write to, suggested in the To and Cc fields while
/// you type. Kept per account in the store's `contacts` table, so suggestions
/// come from the Mac and never wait on a provider.
///
/// Where they come from:
/// * **Mail you sent**: every To and Cc recipient. The strongest signal.
/// * **Mail people sent you**: the sender, when the mail is from a person
///   (category People, no unsubscribe link, not a no-reply address).
/// * **The account's address book**: Google Contacts for Gmail accounts,
///   Outlook contacts and the people you write to most for Outlook accounts
///   (`AddressBook`).
struct Contact: Equatable, Hashable, Identifiable, Sendable {
    /// Lowercased.
    var email: String
    var name: String
    var id: String { email }

    /// The recipient as it is written into a To or Cc field: `Name <address>`,
    /// or the address alone when there is no name or the name holds a
    /// character that separates recipients (a comma would split it in two).
    var fieldText: String {
        guard !name.isEmpty, name.rangeOfCharacter(from: Self.unsafeNameCharacters) == nil else { return email }
        return "\(name) <\(email)>"
    }

    private static let unsafeNameCharacters = CharacterSet(charactersIn: ",;\"<>\n\r")
}

/// One appearance of an address in a message.
struct ContactSighting: Equatable, Sendable {
    var email: String
    var name: String
    /// True when the account sent the message to this address, false when the
    /// address wrote to the account.
    var sent: Bool
    var date: Date
}

/// What a set of sightings adds to one contact: how often the account wrote
/// to and heard from the address, when last, and the newest name seen for it.
struct ContactTally: Equatable, Sendable {
    var name = ""
    var nameDate = Date.distantPast
    var sentCount = 0
    var receivedCount = 0
    var lastContacted = Date.distantPast

    mutating func add(_ s: ContactSighting) {
        if s.sent { sentCount += 1 } else { receivedCount += 1 }
        lastContacted = max(lastContacted, s.date)
        if !s.name.isEmpty, s.date >= nameDate {
            name = s.name
            nameDate = s.date
        }
    }

    /// Sightings summed per account and address.
    static func tallies(_ sightings: [(account: String, sighting: ContactSighting)]) -> [ContactKey: ContactTally] {
        var out: [ContactKey: ContactTally] = [:]
        for (account, s) in sightings {
            out[ContactKey(account: account, email: s.email), default: ContactTally()].add(s)
        }
        return out
    }
}

struct ContactKey: Hashable, Sendable {
    var account: String
    var email: String
}

enum ContactHarvest {

    /// The addresses a message adds to its account's contacts. Mail the
    /// account sent gives every To and Cc recipient; mail it received from a
    /// person gives the sender. Drafts and spam give nothing, and neither do
    /// newsletters, notifications or no-reply senders.
    static func sightings(in m: Message) -> [ContactSighting] {
        let roles = m.state.roles
        guard !roles.contains(.drafts), !roles.contains(.spam) else { return [] }
        if roles.contains(.sent) {
            return unique((m.to + m.cc).compactMap { raw in
                let (name, email) = MessageParser.splitAddress(raw)
                return sighting(name: name, email: email, sent: true, date: m.date)
            })
        }
        guard isFromPerson(m) else { return [] }
        return sighting(name: m.fromName, email: m.fromEmail, sent: false, date: m.date).map { [$0] } ?? []
    }

    private static func isFromPerson(_ m: Message) -> Bool {
        m.category == .people && m.listUnsubscribe == nil && !isAutomated(m.fromEmail)
    }

    /// Addresses machines send from: no-reply, bounces, notifications.
    static func isAutomated(_ email: String) -> Bool {
        let local = email.split(separator: "@").first.map(String.init)?.lowercased() ?? ""
        let compact = local.filter { $0.isLetter || $0.isNumber }
        if automatedMarkers.contains(where: compact.contains) { return true }
        return automatedPrefixes.contains(where: compact.hasPrefix)
    }

    private static let automatedMarkers = ["noreply", "donotreply", "mailerdaemon"]
    private static let automatedPrefixes = ["postmaster", "bounce", "notification"]

    private static func sighting(name: String, email: String, sent: Bool, date: Date) -> ContactSighting? {
        guard let address = normalisedAddress(email) else { return nil }
        return ContactSighting(email: address, name: cleanName(name, email: address), sent: sent, date: date)
    }

    /// The address lowercased, or nil when it cannot be one.
    static func normalisedAddress(_ raw: String) -> String? {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
              address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return address
    }

    /// A display name without its quotes, and empty when it is only the
    /// address again (`"bob@x.com" <bob@x.com>`).
    static func cleanName(_ raw: String, email: String) -> String {
        let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'\t"))
        return name.lowercased() == email || name.contains("@") ? "" : name
    }

    private static func unique(_ sightings: [ContactSighting]) -> [ContactSighting] {
        var seen: Set<String> = []
        return sightings.filter { seen.insert($0.email).inserted }
    }
}

enum ContactSearch {

    /// What a query is matched against: the name's words, the whole address,
    /// the address's local part split at `.`, `_`, `-` and `+`, and its
    /// domain. Lowercased, without accents, and each word preceded by a space,
    /// so `LIKE '% term%'` finds a word that starts with the term.
    static func searchText(name: String, email: String) -> String {
        let address = fold(email)
        let parts = address.split(separator: "@", maxSplits: 1).map(String.init)
        let local = parts.first ?? address
        let words = fold(name).split(whereSeparator: \.isWhitespace).map(String.init)
            + [address]
            + local.split(whereSeparator: { ".-_+".contains($0) }).map(String.init)
            + parts.dropFirst()
        return " " + words.joined(separator: " ")
    }

    /// Where `terms` match in `text`, for drawing the matches in bold: for
    /// each term, its first match at the start of a word (a word starts after
    /// anything that is not a letter or digit, so `karanja` in
    /// `denis.karanja@x.com` is one).
    static func matches(in text: String, terms: [String]) -> [Range<String.Index>] {
        let starts = wordStarts(text)
        return terms.compactMap { term in
            starts.lazy.compactMap { start in
                text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .anchored], range: start..<text.endIndex)
            }.first
        }
    }

    private static func wordStarts(_ text: String) -> [String.Index] {
        var starts: [String.Index] = []
        var previous: Character?
        for index in text.indices {
            if previous.map({ !$0.isLetter && !$0.isNumber }) ?? true { starts.append(index) }
            previous = text[index]
        }
        return starts
    }

    /// The words of what was typed, folded the same way as `searchText`.
    /// Quotes and angle brackets are dropped, so `"Ian` and `<ian` search
    /// for `ian`.
    static func terms(_ query: String) -> [String] {
        fold(query)
            .split(whereSeparator: { $0.isWhitespace || "\"'<>()".contains($0) })
            .map(String.init)
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }
}

/// Which recipients are outside the sending account's organisation, drawn
/// as amber chips the way Gmail draws them. An organisation is the domains
/// of the account's own addresses that are not free mail (gmail.com,
/// icloud.com…): a personal account has none, so nobody is marked. A
/// recipient is inside when their domain is one of those or a subdomain of
/// one.
enum RecipientDomains {

    static func organisation(of account: Account) -> Set<String> {
        let addresses = [account.email] + account.sendAs.map(\.email)
        return Set(addresses.compactMap(domain).filter { !Avatars.freeMail.contains($0) })
    }

    static func isOutside(_ email: String, organisation: Set<String>) -> Bool {
        guard !organisation.isEmpty, let domain = domain(of: email) else { return false }
        return !organisation.contains { domain == $0 || domain.hasSuffix("." + $0) }
    }

    private static func domain(of email: String) -> String? {
        ContactHarvest.normalisedAddress(email)?.split(separator: "@").last.map(String.init)
    }
}
