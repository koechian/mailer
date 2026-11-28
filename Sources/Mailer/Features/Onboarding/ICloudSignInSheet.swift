import SwiftUI

/// Signs an iCloud account in with an app-specific password. iCloud offers
/// third-party mail apps no other way: the Apple Account password itself is
/// refused, and Apple's own sign-in is only for apps Apple has approved.
struct ICloudSignInSheet: View {
    let model: AppModel
    /// Signing an existing account in again: its address is fixed.
    var existing: Account?
    var onConnected: (Account) -> Void = { _ in }
    /// Shown inside another sheet (the account chooser): Cancel goes back
    /// to it, and signing in leaves the next step to it instead of closing.
    var onBack: (() -> Void)?

    @State private var email = ""
    @State private var name = ""
    @State private var password = ""
    @State private var appleAccount = ""
    @State private var customDomain = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    private static let passwordsPage = URL(string: "https://account.apple.com/account/manage/section/security")!

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(existing == nil ? "Add an iCloud account" : "Sign in to iCloud again")
                .font(.ui(17, .semibold)).foregroundStyle(Theme.ink)
            Text("iCloud needs an app-specific password for Mailer, not your Apple Account password. Create one under Sign-In and Security → App-Specific Passwords, then paste it here. Changing your Apple Account password signs Mailer out.")
                .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            Link(destination: Self.passwordsPage) {
                HStack(spacing: 6) { IconView(.key, size: 14); Text("Open account.apple.com") }
            }
            .font(.calloutStrong).foregroundStyle(Theme.accent)

            VStack(alignment: .leading, spacing: 8) {
                TextField("iCloud address (name@icloud.com)", text: $email)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.username)
                    .disabled(existing != nil)
                if existing == nil {
                    TextField("Your name, as recipients see it (optional)", text: $name)
                        .textFieldStyle(.roundedBorder)
                }
                SecureField("App-specific password (xxxx-xxxx-xxxx-xxxx)", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(signIn)
                Toggle("This is a custom-domain address", isOn: $customDomain)
                    .font(.callout)
                if customDomain {
                    TextField("Your Apple Account's @icloud.com address", text: $appleAccount)
                        .textFieldStyle(.roundedBorder)
                    Text("iCloud signs custom-domain addresses in with the account's own @icloud.com address.")
                        .font(.caption).foregroundStyle(Theme.muted)
                }
            }

            if let failure {
                Text(failure).font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button(onBack == nil ? "Cancel" : "Back") { if let onBack { onBack() } else { dismiss() } }
                    .buttonStyle(QuietButtonStyle(height: 34))
                Button(action: signIn) {
                    HStack(spacing: 8) {
                        if model.addingAccount { ProgressView().controlSize(.small) }
                        Text(model.addingAccount ? "Signing in…" : "Sign in")
                    }
                }
                .buttonStyle(AccentButtonStyle(height: 34))
                .disabled(!isComplete || model.addingAccount)
                .keyboardShortcut(.return, modifiers: [])
            }
        }
        .padding(24)
        .frame(width: 420)
        .onAppear { if let existing { email = existing.email } }
    }

    private var isComplete: Bool {
        email.contains("@") && password.trimmingCharacters(in: .whitespaces).count >= 16
            && (!customDomain || appleAccount.contains("@"))
    }

    private func signIn() {
        guard isComplete, !model.addingAccount else { return }
        failure = nil
        Task {
            do {
                let account = try await model.connectICloud(
                    email: email, appleAccount: customDomain ? appleAccount : nil, password: password,
                    name: name.trimmingCharacters(in: .whitespaces))
                if onBack == nil { dismiss() }
                onConnected(account)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
