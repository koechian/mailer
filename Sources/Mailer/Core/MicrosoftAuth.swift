import AppKit
import AuthenticationServices

struct MicrosoftProfile: Equatable, Sendable {
    var email: String
    var name: String?
}

/// OAuth 2 with PKCE against Microsoft's identity platform, for personal
/// Outlook.com, Hotmail and Live accounts. The same shape as `GoogleAuth`:
/// `ASWebAuthenticationSession` and no client secret, rather than Microsoft's
/// MSAL library, whose token cache needs a Keychain access group that only
/// a notarised, provisioned app can have.
///
/// Microsoft replaces the refresh token on every use (it lasts 90 days from
/// the last use), so each refresh saves the new one.
@MainActor
final class MicrosoftAuth {

    static let shared = MicrosoftAuth()

    private struct Session { var accessToken: String; var expiresAt: Date }
    private var sessions: [String: Session] = [:]
    private var refreshing: [String: Task<Void, Error>] = [:]
    private let presenter = AuthPresenter()
    private var webSession: ASWebAuthenticationSession?

    private static func tokenKey(_ email: String) -> String { "microsoft.refresh:\(email.lowercased())" }

    static var isConfigured: Bool { Config.microsoftClientID != nil }

    // MARK: Public

    func signIn(hint: String? = nil) async throws -> MicrosoftProfile {
        guard let clientID = Config.microsoftClientID else {
            throw MailerError("This build of Mailer has no Microsoft sign-in set up.")
        }
        let verifier = GoogleAuth.makeCodeVerifier()
        let code = try await authorize(clientID: clientID, challenge: GoogleAuth.challenge(for: verifier), hint: hint)
        let token = try await postToken([
            "client_id": clientID,
            "code": code,
            "code_verifier": verifier,
            "grant_type": "authorization_code",
            "redirect_uri": Config.microsoftRedirectURI,
            "scope": Self.signInScopes
        ])
        guard let refresh = token.refreshToken else {
            throw MailerError("Microsoft did not return a refresh token. Sign in again.")
        }
        let profile = try await fetchProfile(accessToken: token.accessToken)
        Keychain.set(refresh, for: Self.tokenKey(profile.email))
        Self.recordContactScopes(grantedIn: token.scope, for: profile.email)
        sessions[profile.email] = Session(accessToken: token.accessToken,
                                          expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn)))
        return profile
    }

    func hasToken(for email: String) -> Bool { Keychain.get(Self.tokenKey(email)) != nil }

    /// Forgets the sign-in. Microsoft has no endpoint to revoke a single
    /// refresh token from a public client; removing Mailer at
    /// account.live.com/consent/Manage revokes it.
    func signOut(_ email: String) {
        Keychain.delete(Self.tokenKey(email))
        UserDefaults.standard.removeObject(forKey: Self.contactScopesKey(email))
        sessions[email.lowercased()] = nil
    }

    // MARK: Contact scopes

    private static var signInScopes: String {
        (Config.microsoftScopes + Config.microsoftContactScopes).joined(separator: " ")
    }

    nonisolated static func contactScopesKey(_ email: String) -> String { "microsoft.contactScopes.\(email.lowercased())" }

    /// Remembers which contact scopes a sign-in granted, from its token
    /// response's `scope`.
    nonisolated static func recordContactScopes(grantedIn scope: String?, for email: String) {
        UserDefaults.standard.set(contactScopes(grantedIn: scope), forKey: contactScopesKey(email))
    }

    /// The contact scopes an account granted at its last sign-in. Empty for
    /// accounts that signed in before Mailer asked for them.
    nonisolated static func grantedContactScopes(_ email: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: contactScopesKey(email)) ?? []
    }

    /// The scopes a refresh asks for: the mail scopes, and the contact
    /// scopes only where the account granted them.
    nonisolated static func refreshScopes(_ email: String) -> String {
        (Config.microsoftScopes + grantedContactScopes(email)).joined(separator: " ")
    }

    /// Which contact scopes a token response's `scope` lists. Microsoft
    /// writes Graph scopes either bare (`Contacts.Read`) or with the
    /// resource in front (`https://graph.microsoft.com/Contacts.Read`).
    nonisolated static func contactScopes(grantedIn scope: String?) -> [String] {
        let granted = (scope ?? "").lowercased().split(separator: " ").map { $0.split(separator: "/").last.map(String.init) ?? "" }
        return Config.microsoftContactScopes.filter { granted.contains($0.lowercased()) }
    }

    /// A valid access token for Microsoft Graph, refreshed when it has less
    /// than a minute left.
    func accessToken(for email: String) async throws -> String {
        let email = email.lowercased()
        if let s = sessions[email], s.expiresAt.timeIntervalSinceNow > 60 { return s.accessToken }
        if let task = refreshing[email] {
            try await task.value
        } else {
            guard let refresh = Keychain.get(Self.tokenKey(email)) else {
                throw MailerError("\(email) is signed out. Sign in again from Settings.")
            }
            let task = Task<Void, Error> { try await self.refresh(email: email, token: refresh) }
            refreshing[email] = task
            defer { refreshing[email] = nil }
            try await task.value
        }
        guard let s = sessions[email] else { throw MailerError("Could not refresh the Microsoft session for \(email).") }
        return s.accessToken
    }

    func invalidate(_ email: String) { sessions[email.lowercased()] = nil }

    // MARK: Token endpoint

    private func refresh(email: String, token: String) async throws {
        guard let clientID = Config.microsoftClientID else { throw MailerError("No Microsoft sign-in is set up.") }
        do {
            let t = try await postToken([
                "client_id": clientID,
                "refresh_token": token,
                "grant_type": "refresh_token",
                "scope": Self.refreshScopes(email)
            ])
            if let rotated = t.refreshToken { Keychain.set(rotated, for: Self.tokenKey(email)) }
            sessions[email] = Session(accessToken: t.accessToken, expiresAt: Date().addingTimeInterval(TimeInterval(t.expiresIn)))
        } catch let error as MailerError where error.message.contains("invalid_grant") {
            // Revoked, expired after 90 unused days, or a password change.
            Keychain.delete(Self.tokenKey(email))
            throw MailerError("Microsoft signed \(email) out. Sign in again from Settings.")
        }
    }

    private func postToken(_ fields: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: Config.microsoftAuthority.appendingPathComponent("token"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.map { "\($0.key)=\($0.value.formURLEncoded)" }.joined(separator: "&").utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data)
            throw MailerError(detail?.readable ?? "Microsoft returned \(status).")
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private func fetchProfile(accessToken: String) async throws -> MicrosoftProfile {
        var request = URLRequest(url: Config.graphBase.appendingPathComponent("me"))
        request.url = URL(string: request.url!.absoluteString + "?$select=displayName,mail,userPrincipalName")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        struct Me: Decodable { let displayName: String?; let mail: String?; let userPrincipalName: String? }
        guard (response as? HTTPURLResponse)?.statusCode == 200, let me = try? JSONDecoder().decode(Me.self, from: data),
              let email = me.mail ?? me.userPrincipalName else {
            throw MailerError("Couldn't read your Microsoft account's address.")
        }
        return MicrosoftProfile(email: email.lowercased(), name: me.displayName)
    }

    // MARK: Authorization

    private func authorize(clientID: String, challenge: String, hint: String?) async throws -> String {
        var c = URLComponents(url: Config.microsoftAuthority.appendingPathComponent("authorize"), resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: Config.microsoftRedirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "response_mode", value: "query"),
            .init(name: "scope", value: Self.signInScopes),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "select_account")
        ]
        if let hint { c.queryItems?.append(.init(name: "login_hint", value: hint)) }
        let url = c.url!
        return try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: Config.microsoftRedirectScheme) { callback, error in
                if let error {
                    if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                        cont.resume(throwing: CancellationError())
                    } else {
                        cont.resume(throwing: MailerError(error.localizedDescription))
                    }
                    return
                }
                let items = callback.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
                if let denied = items.first(where: { $0.name == "error" })?.value {
                    let detail = items.first(where: { $0.name == "error_description" })?.value ?? ""
                    cont.resume(throwing: MailerError("Microsoft sign-in failed: \(denied) \(detail)")); return
                }
                guard let code = items.first(where: { $0.name == "code" })?.value else {
                    cont.resume(throwing: MailerError("Microsoft returned no authorization code.")); return
                }
                cont.resume(returning: code)
            }
            session.presentationContextProvider = presenter
            session.prefersEphemeralWebBrowserSession = false
            webSession = session
            if !session.start() { cont.resume(throwing: MailerError("Could not open the sign-in window.")) }
        }
    }
}
