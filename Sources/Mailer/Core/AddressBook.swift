import Foundation

/// Copies each account's address book into the store once a day, so the To
/// and Cc fields can suggest people the account has not mailed since it was
/// connected (Mailer downloads only new mail unless older mail is imported).
///
/// * **Gmail**: your Google contacts and the "other contacts" Gmail saves
///   for everyone you have emailed. The sign-in already grants read access
///   to both, for contact photos (`Config.scopes`).
/// * **Outlook**: your Outlook contacts and the People API's list of the
///   people you write to most (`Config.microsoftContactScopes`). An account
///   that signed in before Mailer asked for these gets them by signing in
///   again; until then it suggests from mail alone.
/// * **iCloud** accounts suggest from mail alone.
actor AddressBook {

    static let shared = AddressBook()

    /// One entry of an address book: a name and the addresses filed under it.
    struct Entry: Equatable, Sendable {
        var name: String
        var emails: [String]
    }

    private static let interval: TimeInterval = 24 * 3600
    private var running: Set<String> = []

    /// Copies the address book of every account that has one and has not
    /// had it copied in the last day. Cheap when none is due.
    func refreshIfDue(_ accounts: [Account]) async {
        for account in accounts where Self.hasAddressBook(account) && isDue(account.email) {
            await refresh(account)
        }
    }

    /// Copies an account's address book now (a new or newly signed-in
    /// account).
    func refresh(_ account: Account) async {
        guard Self.hasAddressBook(account), running.insert(account.email).inserted else { return }
        defer { running.remove(account.email) }
        let source = account.provider == .microsoft ? "Outlook" : "Google Contacts"
        do {
            let entries = try await Self.fetch(account)
            Store.shared.replaceAddressBook(account: account.email, entries: entries)
            UserDefaults.standard.set(Date(), forKey: Self.refreshedKey(account.email))
            Log.write("contacts: copied \(entries.count) addresses from \(source) for \(account.email)")
        } catch {
            Log.warning("contacts: copying \(source) contacts for \(account.email) failed — \(error.localizedDescription)")
        }
    }

    /// Whether Mailer may read the account's address book.
    static func hasAddressBook(_ account: Account) -> Bool {
        switch account.provider {
        case .gmail: true
        case .microsoft: !MicrosoftAuth.grantedContactScopes(account.email).isEmpty
        case .icloud: false
        }
    }

    /// One contact per address, with the first name given for it, in the
    /// order the entries come: a provider lists your own contacts first, so
    /// the name you saved wins over one it guessed.
    static func contacts(from entries: [Entry]) -> [Contact] {
        var order: [String] = []
        var names: [String: String] = [:]
        for entry in entries {
            for raw in entry.emails {
                guard let email = ContactHarvest.normalisedAddress(raw) else { continue }
                if names[email] == nil { order.append(email) }
                if names[email, default: ""].isEmpty { names[email] = ContactHarvest.cleanName(entry.name, email: email) }
            }
        }
        return order.map { Contact(email: $0, name: names[$0] ?? "") }
    }

    private static func fetch(_ account: Account) async throws -> [Contact] {
        if account.provider == .microsoft { return try await OutlookContacts.fetch(account: account.email) }
        return try await GoogleContacts.fetch(account: account.email)
    }

    private func isDue(_ email: String) -> Bool {
        guard let last = UserDefaults.standard.object(forKey: Self.refreshedKey(email)) as? Date else { return true }
        return Date().timeIntervalSince(last) >= Self.interval
    }

    private static func refreshedKey(_ email: String) -> String { "addressBook.refreshed.\(email)" }
}

/// The People API's two contact lists, read in full.
enum GoogleContacts {

    struct Person: Decodable, Sendable {
        struct Name: Decodable, Sendable { let displayName: String? }
        struct Address: Decodable, Sendable { let value: String? }
        let names: [Name]?
        let emailAddresses: [Address]?
    }

    private struct Page: Decodable {
        let connections: [Person]?
        let otherContacts: [Person]?
        let nextPageToken: String?
    }

    /// At most this many pages of 1,000 per list, as a guard against a
    /// paging loop.
    private static let maxPages = 50

    static func fetch(account: String) async throws -> [Contact] {
        let mine = try await list("people/me/connections", field: "personFields", account: account)
        let other = try await list("otherContacts", field: "readMask", account: account)
        return contacts(from: mine + other)
    }

    /// One contact per address. Your own contacts come first, so the name
    /// you saved wins over Gmail's guess.
    static func contacts(from people: [Person]) -> [Contact] {
        AddressBook.contacts(from: people.map { person in
            AddressBook.Entry(name: person.names?.compactMap(\.displayName).first { !$0.isEmpty } ?? "",
                              emails: (person.emailAddresses ?? []).compactMap(\.value))
        })
    }

    private static func list(_ endpoint: String, field: String, account: String) async throws -> [Person] {
        var people: [Person] = []
        var pageToken: String?
        for _ in 0..<maxPages {
            let page = try await fetchPage(endpoint, field: field, pageToken: pageToken, account: account)
            people += (page.connections ?? []) + (page.otherContacts ?? [])
            guard let next = page.nextPageToken, !next.isEmpty else { break }
            pageToken = next
        }
        return people
    }

    private static func fetchPage(_ endpoint: String, field: String, pageToken: String?, account: String) async throws -> Page {
        let token = try await GoogleAuth.shared.accessToken(for: account)
        var c = URLComponents(url: Config.peopleBase.appendingPathComponent(endpoint), resolvingAgainstBaseURL: false)!
        c.queryItems = [.init(name: field, value: "names,emailAddresses"), .init(name: "pageSize", value: "1000")]
            + (pageToken.map { [.init(name: "pageToken", value: $0)] } ?? [])
        var request = URLRequest(url: c.url!)
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw MailerError("Google Contacts answered \(status) for \(endpoint).") }
        return try JSONDecoder().decode(Page.self, from: data)
    }
}

/// An Outlook account's saved contacts and the People API's list of the
/// people it writes to and hears from, each read when the account granted
/// its scope (`MicrosoftAuth.grantedContactScopes`).
enum OutlookContacts {

    /// At most this many pages of 100 saved contacts, as a guard against a
    /// paging loop.
    private static let maxContactPages = 50
    /// The People API's list is ranked by relevance, so its first thousand
    /// are the people worth suggesting.
    private static let peoplePageSize = 100
    private static let maxPeoplePages = 10

    static func fetch(account: String) async throws -> [Contact] {
        let api = GraphAPI(email: account)
        let granted = MicrosoftAuth.grantedContactScopes(account)
        var saved: [GraphAPI.SavedContact] = []
        var people: [GraphAPI.Person] = []
        if granted.contains("Contacts.Read") { saved = try await savedContacts(api) }
        if granted.contains("People.Read") { people = try await relevantPeople(api) }
        return AddressBook.contacts(from: entries(saved: saved, people: people))
    }

    /// Saved contacts first, so the name you gave someone wins over the one
    /// the People API has. Groups and rooms are left out of the People list.
    static func entries(saved: [GraphAPI.SavedContact], people: [GraphAPI.Person]) -> [AddressBook.Entry] {
        let mine = saved.map { contact in
            AddressBook.Entry(name: contact.displayName ?? "", emails: (contact.emailAddresses ?? []).compactMap(\.address))
        }
        let others = people.filter { ($0.personType?.class ?? "Person") == "Person" }.map { person in
            AddressBook.Entry(name: person.displayName ?? "", emails: (person.scoredEmailAddresses ?? []).compactMap(\.address))
        }
        return mine + others
    }

    private static func savedContacts(_ api: GraphAPI) async throws -> [GraphAPI.SavedContact] {
        var page = try await api.savedContacts()
        var contacts = page.value
        for _ in 1..<maxContactPages {
            guard let next = page.nextLink else { break }
            page = try await api.page(next)
            contacts += page.value
        }
        return contacts
    }

    private static func relevantPeople(_ api: GraphAPI) async throws -> [GraphAPI.Person] {
        var people: [GraphAPI.Person] = []
        for index in 0..<maxPeoplePages {
            let page = try await api.people(top: peoplePageSize, skip: index * peoplePageSize)
            people += page.value
            guard page.value.count == peoplePageSize else { break }
        }
        return people
    }
}
