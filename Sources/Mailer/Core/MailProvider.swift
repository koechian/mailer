import Foundation

/// One account's mail service, behind the operations Mailer needs. Each
/// provider decides how to talk to its service (Gmail's REST API, IMAP and
/// SMTP, Microsoft Graph) and turns what it hears into the store's neutral
/// form; `SyncEngine` decides when to call it and keeps calls from
/// overlapping.
///
/// Signing in differs too much between providers to share a shape (a Google
/// sign-in page, an app-specific password), so it stays outside this
/// interface; a provider starts from an account that is already connected.
protocol MailProvider: Sendable {
    var account: String { get }

    /// Whether the account has a saved sign-in. Without one every request
    /// fails, so nothing is attempted.
    @MainActor func isSignedIn() -> Bool

    /// Forgets the saved sign-in and, where the provider allows, revokes it.
    func signOut() async

    /// Applies everything that changed on the provider since the account's
    /// sync position, then moves the position on. The position must not move
    /// past mail that failed to download.
    func synchronise() async throws

    /// Compares the Mac's Inbox with the provider's and repairs any
    /// difference. Cheap enough to run every two minutes.
    func reconcile() async throws

    /// Downloads mail received after `since` (everything when nil) that is
    /// not on the Mac yet. Returns how many messages it set out to fetch.
    func importMessages(since: Date?, progress: (@Sendable (SyncEngine.ImportProgress) async -> Void)?) async throws -> Int

    /// Fetches the rest of a conversation the Mac has only part of.
    func completeThread(_ threadID: String) async throws

    /// Searches the provider's server for mail matching `query`, downloads any
    /// messages not yet on this Mac, and saves them to the local store.
    /// Returns the number of newly saved messages.
    func searchRemote(_ query: SearchQuery, limit: Int) async throws -> Int

    /// Keeps a live connection that calls `onChange` whenever the provider
    /// reports new activity, until the calling task is cancelled.
    func watch(onChange: @escaping @Sendable () async -> Void) async

    /// The state as the provider will report it after a change reaches it,
    /// so the screen shows what the next sync would.
    func normalised(_ state: MailState, to: [String]) -> MailState

    /// Sends the difference between two states of one message.
    func push(from old: MailState, to new: MailState, remoteID: String) async throws

    /// Sends a finished RFC 822 message, as a reply in `threadID` if given.
    func send(_ mime: Data, threadID: String?) async throws

    /// Saves a draft on the provider (creating one, or replacing `replacingRemoteID`).
    /// `replyToRemoteID` names the message being answered when creating a reply draft.
    func saveDraft(_ draft: Draft, replyToRemoteID: String?, replacingRemoteID: String?) async throws -> SavedDraft

    /// Removes a draft from the provider (when sent or discarded).
    func deleteDraft(remoteID: String, draftID: String?) async throws

    /// An attachment's bytes.
    func attachmentData(_ attachment: Attachment, remoteID: String) async throws -> Data
}

extension MailProvider {
    func searchRemote(_ query: SearchQuery, limit: Int) async throws -> Int { 0 }
}

/// What a provider reports back after saving a draft.
struct SavedDraft: Equatable, Sendable {
    /// The provider's message ID (stored in `message_remote`).
    var remoteID: String
    /// The provider's thread/conversation ID, if assigned.
    var threadID: String?
    /// Provider draft resource ID when distinct from `remoteID` (Gmail).
    var draftID: String?
}

/// Failures every provider can report, which the sync engine handles the
/// same way whatever the provider.
enum ProviderError: Error, LocalizedError {
    /// The provider asked Mailer to slow down. Retrying straight away only
    /// spends more of its budget, so the account is paused for a minute.
    case rateLimited(ProviderKind)

    var errorDescription: String? {
        switch self {
        case .rateLimited(let kind): "\(kind.title) asked Mailer to slow down for a minute."
        }
    }
}

/// What a provider tells the rest of the app while it works.
struct SyncEvents: Sendable {
    /// Something in the store changed; the UI should reload what it shows.
    var storeChanged: @Sendable () async -> Void = {}
    /// Mail that just arrived, for notifications and code detection.
    var mailArrived: @Sendable ([Message]) async -> Void = { _ in }
}

enum MailProviders {
    /// The provider for an account.
    static func make(_ account: Account, events: SyncEvents = SyncEvents()) -> any MailProvider {
        switch account.provider {
        case .gmail: GmailProvider(account: account.email, events: events)
        case .icloud: ICloudProvider(account: account.email, events: events)
        case .microsoft: MicrosoftProvider(account: account.email, events: events)
        }
    }

    /// The provider for an account known by its address; Gmail when the
    /// address is not (or no longer) a connected account.
    static func make(_ email: String, events: SyncEvents = SyncEvents()) -> any MailProvider {
        let account = Store.shared.accounts().first { $0.email == email } ?? Account(email: email)
        return make(account, events: events)
    }
}
