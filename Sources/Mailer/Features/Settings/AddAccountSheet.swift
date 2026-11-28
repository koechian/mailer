import SwiftUI

/// One place to add any kind of account: pick the provider, then sign in
/// the way that provider asks (Google's or Microsoft's sign-in page, or
/// iCloud's app-specific password). In Settings the sheet then offers to
/// import older mail; during onboarding that is the next screen instead.
struct AddAccountSheet: View {
    let model: AppModel
    /// Offer "Import older emails?" in this sheet once connected.
    var offerImport = true
    var onConnected: (Account) -> Void = { _ in }

    private enum Step: Equatable {
        case choose
        case iCloud
        case importMail(Account)
    }

    @State private var step: Step = .choose
    @State private var waitingFor: ProviderKind?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        switch step {
        case .choose: chooser
        case .iCloud:
            ICloudSignInSheet(model: model, onConnected: finished, onBack: { step = .choose })
        case .importMail(let account):
            ImportSheet(model: model, account: account)
        }
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add an account").font(.ui(17, .semibold)).foregroundStyle(Theme.ink)
            Text("Mail is kept on this Mac and goes straight between it and your provider.")
                .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 6) {
                ProviderOption(title: ProviderKind.gmail.title, detail: googleDetail,
                               waiting: waitingFor == .gmail, enabled: Config.isConfigured) { signIn(.gmail) }
                ProviderOption(title: "Outlook", detail: outlookDetail,
                               waiting: waitingFor == .microsoft, enabled: MicrosoftAuth.isConfigured) { signIn(.microsoft) }
                ProviderOption(title: ProviderKind.icloud.title, detail: "iCloud Mail, with an app-specific password",
                               waiting: false, enabled: true) { step = .iCloud }
            }
            .disabled(model.addingAccount)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(QuietButtonStyle(height: 34, fullWidth: false))
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    private var googleDetail: String {
        Config.isConfigured ? "Gmail and Google Workspace" : "Needs a Google client ID first (README → Google setup)"
    }

    private var outlookDetail: String {
        MicrosoftAuth.isConfigured ? "Outlook.com, Hotmail and Live" : "Not set up in this build of Mailer"
    }

    /// Google and Microsoft sign in on their own page; this sheet waits.
    private func signIn(_ provider: ProviderKind) {
        waitingFor = provider
        Task {
            let account = provider == .microsoft ? await model.connectMicrosoft() : await model.connectAccount()
            waitingFor = nil
            if let account { finished(account) }
        }
    }

    private func finished(_ account: Account) {
        onConnected(account)
        if offerImport { step = .importMail(account) } else { dismiss() }
    }
}

private struct ProviderOption: View {
    let title: String
    let detail: String
    let waiting: Bool
    let enabled: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                IconView(.mail, size: 18).foregroundStyle(enabled ? Theme.ink : Theme.muted2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.calloutStrong).foregroundStyle(enabled ? Theme.ink : Theme.muted)
                    Text(detail).font(.caption).foregroundStyle(Theme.muted)
                }
                Spacer()
                if waiting {
                    ProgressView().controlSize(.small)
                } else {
                    IconView(.chevronDown, size: 14).rotationEffect(.degrees(-90)).foregroundStyle(Theme.muted2)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .fill(hovering && enabled ? Theme.fillHover : Theme.panel))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous).strokeBorder(Theme.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering = $0 }
    }
}
