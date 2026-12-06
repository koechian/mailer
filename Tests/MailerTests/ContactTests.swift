import XCTest
import SQLite3
@testable import Mailer

final class ContactTests: XCTestCase {

    private let me = "me@x.com"

    private func temporaryPath() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("mailer-contacts-test-\(UUID()).sqlite").path
    }

    private func message(_ id: String, account: String? = nil, roles: Set<MailboxRole> = [.inbox],
                         fromName: String = "Rico", fromEmail: String = "rico@figma.com",
                         to: [String] = [], cc: [String] = [], category: MailCategory = .people,
                         listUnsubscribe: String? = nil, minutesAgo: Double = 1) -> FetchedMessage {
        FetchedMessage(remoteID: id, message: Message(
            id: "", account: account ?? me, threadID: id, date: Date().addingTimeInterval(-minutesAgo * 60),
            fromName: fromName, fromEmail: fromEmail, to: to, cc: cc, replyTo: nil, subject: "Hello",
            snippet: "", bodyText: "", bodyHTML: nil, state: MailState(roles: roles), attachments: [],
            category: category, verified: true, messageIDHeader: nil, references: nil,
            listUnsubscribe: listUnsubscribe))
    }

    private func sent(_ id: String, to: [String], cc: [String] = [], minutesAgo: Double = 1) -> FetchedMessage {
        message(id, roles: [.sent], fromName: "Me", fromEmail: me, to: to, cc: cc, minutesAgo: minutesAgo)
    }

    private func emails(_ query: String, _ store: Store, account: String? = nil) -> [String] {
        store.contacts(matching: query, account: account ?? me).map(\.email)
    }

    // MARK: Harvest

    func testSentMailGivesEveryRecipientOnce() {
        let m = sent("s", to: ["Ana Díaz <Ana@Figma.com>", "\"bob@x.com\" <bob@x.com>"], cc: ["ana@figma.com", "not an address"])
        XCTAssertEqual(ContactHarvest.sightings(in: m.message).map(\.email), ["ana@figma.com", "bob@x.com"])
        XCTAssertEqual(ContactHarvest.sightings(in: m.message).map(\.name), ["Ana Díaz", ""],
                       "a name that is only the address again is no name")
        XCTAssertTrue(ContactHarvest.sightings(in: m.message).allSatisfy(\.sent))
    }

    func testReceivedMailGivesThePersonWhoWrote() {
        let person = message("p", to: [me])
        XCTAssertEqual(ContactHarvest.sightings(in: person.message).map(\.email), ["rico@figma.com"])
        XCTAssertEqual(ContactHarvest.sightings(in: person.message).first?.sent, false)

        let none = [
            message("n1", category: .newsletters),
            message("n2", listUnsubscribe: "<mailto:unsubscribe@figma.com>"),
            message("n3", fromEmail: "no-reply@figma.com"),
            message("n4", fromEmail: "notifications@github.com"),
            message("n5", fromEmail: "MAILER-DAEMON@googlemail.com"),
            message("n6", roles: [.spam]),
            message("n7", roles: [.drafts], to: ["ana@figma.com"])
        ]
        for m in none {
            XCTAssertEqual(ContactHarvest.sightings(in: m.message), [], m.remoteID)
        }
    }

    // MARK: Store

    func testSuggestsMatchesOfAnyWordBestFirst() {
        let store = Store(path: temporaryPath())
        store.ingest([
            sent("s1", to: ["Ana Díaz <ana.diaz@figma.com>"], minutesAgo: 60),
            sent("s2", to: ["Jane Doe <jane@savannah.co.ke>"], minutesAgo: 30),
            message("r1", fromName: "Anaïs Martin", fromEmail: "anais@studio.fr", minutesAgo: 10),
            message("r2", fromName: "Rico", fromEmail: "rico@figma.com", minutesAgo: 5),
            message("r3", fromName: "Daily Digest", fromEmail: "digest@news.com", category: .newsletters)
        ])
        // Someone you wrote to comes before someone who only wrote to you.
        XCTAssertEqual(emails("ana", store), ["ana.diaz@figma.com", "anais@studio.fr"])
        XCTAssertEqual(emails("diaz", store), ["ana.diaz@figma.com"], "accents fold; the address's parts are words")
        XCTAssertEqual(emails("ANA d", store), ["ana.diaz@figma.com"], "every word must match")
        XCTAssertEqual(emails("figma", store), ["ana.diaz@figma.com", "rico@figma.com"], "the domain matches")
        XCTAssertEqual(emails("jane@sav", store), ["jane@savannah.co.ke"])
        XCTAssertEqual(emails("\"Jane", store), ["jane@savannah.co.ke"], "quotes are not part of the search")
        XCTAssertEqual(emails("oe", store), [], "words match from their start")
        XCTAssertEqual(emails("digest", store), [], "newsletters are never suggested")
        XCTAssertEqual(emails("", store), [])
        XCTAssertEqual(emails("100%", store), [], "LIKE wildcards are searched for literally")
        XCTAssertEqual(store.contacts(matching: "ana", account: me).first?.name, "Ana Díaz")
    }

    func testEachAccountHasItsOwnContacts() {
        let store = Store(path: temporaryPath())
        store.ingest([sent("s1", to: ["Ana <ana@figma.com>"])])
        store.ingest([message("w1", account: "work@x.com", fromName: "Wanjiru", fromEmail: "wanjiru@work.com")])
        XCTAssertEqual(emails("a", store), ["ana@figma.com"])
        XCTAssertEqual(emails("wan", store), [])
        XCTAssertEqual(emails("wan", store, account: "work@x.com"), ["wanjiru@work.com"])

        store.removeAccount("work@x.com")
        XCTAssertEqual(emails("wan", store, account: "work@x.com"), [])
    }

    func testFetchingAMessageAgainDoesNotCountItTwice() {
        let store = Store(path: temporaryPath())
        // Zoe has written twice, Zack once. Zack's one message, fetched
        // three times, must not overtake her.
        store.ingest([
            message("z1", fromName: "Zoe", fromEmail: "zoe@x.com", minutesAgo: 2),
            message("z2", fromName: "Zoe", fromEmail: "zoe@x.com", minutesAgo: 2),
            message("k1", fromName: "Zack", fromEmail: "zack@x.com", minutesAgo: 2)
        ])
        for _ in 0..<3 { store.ingest([message("k1", fromName: "Zack", fromEmail: "zack@x.com", minutesAgo: 2)]) }
        XCTAssertEqual(emails("z", store), ["zoe@x.com", "zack@x.com"])
    }

    func testNewestNameWinsUnlessTheAddressBookNamedThem() {
        let store = Store(path: temporaryPath())
        store.ingest([message("a", fromName: "R.", fromEmail: "rico@figma.com", minutesAgo: 10)])
        store.ingest([message("b", fromName: "Rico Ortiz", fromEmail: "rico@figma.com", minutesAgo: 5)])
        store.ingest([message("c", fromName: "Old Name", fromEmail: "rico@figma.com", minutesAgo: 60)])
        XCTAssertEqual(store.contacts(matching: "rico", account: me).first?.name, "Rico Ortiz")
        XCTAssertEqual(emails("ortiz", store), ["rico@figma.com"], "the name kept is the one searched")

        store.replaceAddressBook(account: me, entries: [Contact(email: "rico@figma.com", name: "Rico (Figma)")])
        store.ingest([message("d", fromName: "Rico O", fromEmail: "rico@figma.com", minutesAgo: 1)])
        XCTAssertEqual(store.contacts(matching: "rico", account: me).first?.name, "Rico (Figma)")
    }

    func testAddressBookIsReplacedWholeAndMailHistoryStays() {
        let store = Store(path: temporaryPath())
        store.ingest([sent("s1", to: ["Ana <ana@figma.com>"])])
        store.replaceAddressBook(account: me, entries: [
            Contact(email: "ana@figma.com", name: "Ana Díaz"),
            Contact(email: "mum@family.com", name: "Mum")
        ])
        XCTAssertEqual(emails("mum", store), ["mum@family.com"], "suggested though never mailed from this Mac")
        XCTAssertEqual(store.contacts(matching: "ana", account: me).first?.name, "Ana Díaz")

        store.replaceAddressBook(account: me, entries: [])
        XCTAssertEqual(emails("mum", store), [], "gone from the address book and never mailed")
        XCTAssertEqual(emails("ana", store), ["ana@figma.com"], "mail history keeps them")
    }

    func testMigrationFillsContactsFromMailAlreadyStored() throws {
        let path = temporaryPath()
        do {
            let store = Store(path: path)
            store.ingest([sent("s1", to: ["Ana <ana@figma.com>"]), message("r1", fromName: "Rico", fromEmail: "rico@figma.com")])
        }
        // Make it the version 4 file an earlier release left: no contacts.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "DROP TABLE contacts; PRAGMA user_version = 4;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let migrated = Store(path: path)
        XCTAssertEqual(emails("figma", migrated), ["ana@figma.com", "rico@figma.com"])
        XCTAssertEqual(migrated.contacts(matching: "ana", account: me).first?.name, "Ana")
    }

    func testSuggestionSpeed() {
        let store = Store(path: temporaryPath())
        store.ingest((0..<5000).map { i in
            message("bulk\(i)", fromName: "Person \(i)", fromEmail: "person\(i)@company\(i % 50).com", minutesAgo: Double(i))
        })
        let t0 = Date()
        let hits = store.contacts(matching: "pers", account: me)
        let elapsed = Date().timeIntervalSince(t0)
        print("MEASURED contacts(5000) = \(Int(elapsed * 1000)) ms")
        XCTAssertEqual(hits.count, 8)
        XCTAssertEqual(hits.first?.email, "person0@company0.com", "the most recent first, all else equal")
        XCTAssertLessThan(elapsed, 0.05)
    }

    // MARK: The field

    func testRecipientTextInAField() {
        XCTAssertEqual(Contact(email: "ana@figma.com", name: "Ana Díaz").fieldText, "Ana Díaz <ana@figma.com>")
        XCTAssertEqual(Contact(email: "j@x.com", name: "Doe, Jane").fieldText, "j@x.com",
                       "a comma in the name would split it into two recipients")
        XCTAssertEqual(Contact(email: "j@x.com", name: "").fieldText, "j@x.com")
    }

    func testTypedWordsAreFoundAtTheStartOfWords() {
        func bold(_ text: String, _ query: String) -> [String] {
            ContactSearch.matches(in: text, terms: ContactSearch.terms(query)).map { String(text[$0]) }
        }
        XCTAssertEqual(bold("Denis Karanja", "deni"), ["Deni"])
        XCTAssertEqual(bold("denis.karanja@savannahinformatics.com", "deni"), ["deni"])
        XCTAssertEqual(bold("dennis.karanja@savannahinformatics.com", "deni"), [], "not the start of any word")
        XCTAssertEqual(bold("denis.karanja@slade360.co.ke", "kar sla"), ["kar", "sla"])
        XCTAssertEqual(bold("José Núñez", "nun"), ["Núñ"], "accents fold")
        XCTAssertEqual(bold("Ana", ""), [])
    }

    func testOutsideTheOrganisation() {
        let work = Account(email: "ian@savannahinformatics.com", name: "Ian", pictureURL: nil,
                           sendAs: [SendAs(email: "ian@slade360.co.ke", name: "Ian", isDefault: false)])
        let organisation = RecipientDomains.organisation(of: work)
        XCTAssertEqual(organisation, ["savannahinformatics.com", "slade360.co.ke"])
        XCTAssertTrue(RecipientDomains.isOutside("vboore@safaricom.co.ke", organisation: organisation))
        XCTAssertFalse(RecipientDomains.isOutside("denis@savannahinformatics.com", organisation: organisation))
        XCTAssertFalse(RecipientDomains.isOutside("ops@mail.slade360.co.ke", organisation: organisation), "subdomains are inside")
        XCTAssertFalse(RecipientDomains.isOutside("not an address", organisation: organisation))

        let personal = Account(email: "me@gmail.com", name: "Me", pictureURL: nil)
        XCTAssertEqual(RecipientDomains.organisation(of: personal), [])
        XCTAssertFalse(RecipientDomains.isOutside("anyone@figma.com", organisation: RecipientDomains.organisation(of: personal)),
                       "a personal account has no organisation, so nobody is marked")
    }

    func testRecipientNamesAreEncodedInHeaders() throws {
        XCTAssertEqual(Draft.headerAddress("Ana Díaz <ana@figma.com>"), "=?UTF-8?B?QW5hIETDrWF6?= <ana@figma.com>")
        XCTAssertEqual(Draft.headerAddress("Rico O. <rico@figma.com>"), "\"Rico O.\" <rico@figma.com>")
        XCTAssertEqual(Draft.headerAddress("Jane Doe <jane@x.com>"), "Jane Doe <jane@x.com>")
        XCTAssertEqual(Draft.headerAddress("jane@x.com"), "jane@x.com")

        let draft = Draft(account: me, from: SendAs(email: me, name: "Me", isDefault: true),
                          to: "Ana Díaz <ana@figma.com>, Rico O. <rico@figma.com>", cc: "jane@x.com", subject: "Hi")
        let headers = MIMEParser.headerMap(MIMEParser.parse(try draft.mime()).headers)
        // What the iCloud sender reads back to address the envelope.
        let recipients = (MessageParser.addressList(headers["to"]) + MessageParser.addressList(headers["cc"])).map(SMTPClient.address)
        XCTAssertEqual(recipients, ["ana@figma.com", "rico@figma.com", "jane@x.com"])
        XCTAssertEqual(MessageParser.addressList(headers["to"]).first, "Ana Díaz <ana@figma.com>")
    }

    // MARK: Google Contacts

    func testGoogleContactsOneEntryPerAddressYourNamesFirst() throws {
        let json = """
        [
          {"names": [{"displayName": "Ana Díaz"}], "emailAddresses": [{"value": "Ana@Figma.com"}, {"value": "ana@home.org"}]},
          {"emailAddresses": [{"value": "nameless@x.com"}]},
          {"names": [{"displayName": "Ana (from Gmail)"}], "emailAddresses": [{"value": "ana@figma.com"}]},
          {"names": [{"displayName": "Nameless Found"}], "emailAddresses": [{"value": "nameless@x.com"}]},
          {"names": [{"displayName": "No Address"}]},
          {"emailAddresses": [{"value": "broken"}]}
        ]
        """
        let people = try JSONDecoder().decode([GoogleContacts.Person].self, from: Data(json.utf8))
        XCTAssertEqual(GoogleContacts.contacts(from: people), [
            Contact(email: "ana@figma.com", name: "Ana Díaz"),
            Contact(email: "ana@home.org", name: "Ana Díaz"),
            Contact(email: "nameless@x.com", name: "Nameless Found")
        ])
    }

    // MARK: Outlook contacts

    /// Pages shaped as Microsoft Graph answers `me/contacts` and `me/people`.
    func testOutlookContactsYourNamesFirstAndPeopleNotGroups() throws {
        let contactsPage = """
        {"value": [
          {"displayName": "Wanjiru Kamau", "emailAddresses": [{"name": "Wanjiru", "address": "Wanjiru@Safaricom.co.ke"}]},
          {"displayName": "", "emailAddresses": [{"name": "otieno@x.com", "address": "otieno@x.com"}]},
          {"displayName": "No Address", "emailAddresses": []}
        ], "@odata.nextLink": "https://graph.microsoft.com/v1.0/me/contacts?$skip=3"}
        """
        let peoplePage = """
        {"value": [
          {"displayName": "Wanjiru K.", "scoredEmailAddresses": [{"address": "wanjiru@safaricom.co.ke", "relevanceScore": 8}],
           "personType": {"class": "Person", "subclass": "PersonalContact"}},
          {"displayName": "Otieno Ouma", "scoredEmailAddresses": [{"address": "otieno@x.com"}], "personType": {"class": "Person"}},
          {"displayName": "Design Team", "scoredEmailAddresses": [{"address": "design@x.com"}], "personType": {"class": "Group"}},
          {"displayName": "Achieng", "scoredEmailAddresses": [{"address": "achieng@y.org"}]}
        ]}
        """
        let saved = try JSONDecoder().decode(GraphAPI.Page<GraphAPI.SavedContact>.self, from: Data(contactsPage.utf8))
        let people = try JSONDecoder().decode(GraphAPI.Page<GraphAPI.Person>.self, from: Data(peoplePage.utf8))
        XCTAssertEqual(saved.nextLink, "https://graph.microsoft.com/v1.0/me/contacts?$skip=3")
        XCTAssertEqual(AddressBook.contacts(from: OutlookContacts.entries(saved: saved.value, people: people.value)), [
            Contact(email: "wanjiru@safaricom.co.ke", name: "Wanjiru Kamau"),
            Contact(email: "otieno@x.com", name: "Otieno Ouma"),
            Contact(email: "achieng@y.org", name: "Achieng")
        ], "the saved name wins, a nameless contact takes the People API's name, groups are left out")
    }

    /// A refresh that asks for a scope the account never granted fails, and
    /// a failed refresh signs the account out, so accounts signed in before
    /// Mailer asked for contacts must keep refreshing with the mail scopes.
    func testOutlookRefreshAsksOnlyForTheContactScopesGranted() {
        XCTAssertEqual(MicrosoftAuth.contactScopes(grantedIn: "Mail.ReadWrite Mail.Send Contacts.Read People.Read openid"),
                       ["Contacts.Read", "People.Read"])
        XCTAssertEqual(MicrosoftAuth.contactScopes(grantedIn: "https://graph.microsoft.com/contacts.read https://graph.microsoft.com/Mail.Send"),
                       ["Contacts.Read"], "Graph scopes may carry the resource and any case")
        XCTAssertEqual(MicrosoftAuth.contactScopes(grantedIn: nil), [])

        let email = "scopes-\(UUID())@outlook.com"
        defer { UserDefaults.standard.removeObject(forKey: MicrosoftAuth.contactScopesKey(email)) }
        let outlook = Account(email: email, name: nil, pictureURL: nil, historyID: nil, sendAs: [], provider: .microsoft)
        let mailOnly = Config.microsoftScopes.joined(separator: " ")

        XCTAssertEqual(MicrosoftAuth.refreshScopes(email), mailOnly, "signed in before contacts were asked for")
        XCTAssertFalse(AddressBook.hasAddressBook(outlook))

        MicrosoftAuth.recordContactScopes(grantedIn: "Mail.ReadWrite Contacts.Read People.Read", for: email)
        XCTAssertEqual(MicrosoftAuth.refreshScopes(email), mailOnly + " Contacts.Read People.Read")
        XCTAssertTrue(AddressBook.hasAddressBook(outlook))

        var iCloud = outlook
        iCloud.provider = .icloud
        XCTAssertFalse(AddressBook.hasAddressBook(iCloud))
    }
}
