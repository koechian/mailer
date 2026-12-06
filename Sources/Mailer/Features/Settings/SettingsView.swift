import SwiftUI

/// Accounts (add, import older mail, remove), notifications and codes, and
/// opening at login. Nothing else.
struct SettingsView: View {
    @Bindable var model: AppModel
    @Bindable var prefs = Preferences.shared
    @State private var importFor: Account?
    @State private var removing: Account?
    /// The iCloud sign-in sheet, for signing an account in again.
    @State private var iCloudSheet: ICloudSheetRequest?
    @State private var addingAccount = false

    private struct ICloudSheetRequest: Identifiable {
        var existing: Account?
        var id: String { existing?.email ?? "new" }
    }
    @State private var notificationsAllowed: Bool?
    /// Sparkle keeps these; read when Settings opens.
    @State private var updatesChecked = false
    @State private var updatesInstalled = false
    @State private var mcpPortText = ""
    @State private var mcpConfigCopied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                section("Accounts") {
                    VStack(spacing: 0) {
                        ForEach(model.accounts) { a in
                            accountRow(a)
                            if a.id != model.accounts.last?.id { Hairline().padding(.leading, 56) }
                        }
                    }
                    .card(radius: Theme.Radius.card)
                    Button { addingAccount = true } label: {
                        HStack(spacing: 8) { IconView(.plus, size: 15); Text("Add account") }
                    }
                    .buttonStyle(QuietButtonStyle(height: 34, fullWidth: false))
                    .disabled(model.addingAccount)
                }

                section("Notifications") {
                    Picker("Notify me about", selection: $prefs.notify) {
                        ForEach(Preferences.Notify.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("Codes always notify, with a Copy code button. Clicking a notification opens the email.")
                        .font(.caption).foregroundStyle(Theme.muted)
                    Toggle("Copy codes to the clipboard automatically", isOn: $prefs.autoCopyCodes)
                        .font(.callout)
                    HStack(spacing: 10) {
                        Circle().fill(notificationsAllowed == true ? Theme.green : Theme.red).frame(width: 7, height: 7)
                        Text(notificationsAllowed == true ? "Notifications are allowed" :
                             notificationsAllowed == false ? "Notifications are off for Mailer" : "Checking notifications…")
                            .font(.callout).foregroundStyle(Theme.body)
                        Spacer()
                        if notificationsAllowed == false {
                            Button("Turn on") {
                                Task {
                                    if await Notifier.shared.requestPermission() { notificationsAllowed = true }
                                    else if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            }
                            .buttonStyle(QuietButtonStyle(height: 30, fullWidth: false))
                        }
                        Button("Send test notification") { Notifier.shared.sendTest() }
                            .buttonStyle(QuietButtonStyle(height: 30, fullWidth: false))
                    }
                    .task {
                        let status = await Notifier.shared.authorizationStatus()
                        notificationsAllowed = status == .authorized || status == .provisional
                    }
                }

                section("Writing help") {
                    Toggle("Suggest quick replies under each email", isOn: $prefs.suggestReplies).font(.callout)
                    Toggle("Finish my sentences as I type (Tab to accept)", isOn: $prefs.ghostText).font(.callout)
                    Toggle("Fix grammar in sentences I've finished", isOn: $prefs.fixGrammar).font(.callout)
                    Text("Runs on \(Writer.backend().title). Nothing you write leaves this Mac.")
                        .font(.caption).foregroundStyle(Theme.muted)
                }

                section("MCP Server") {
                    Toggle("Enable local MCP server", isOn: $prefs.mcpEnabled).font(.callout)
                    HStack(spacing: 8) {
                        Circle()
                            .fill(model.mcpRunning ? Theme.green : (model.mcpError != nil ? Theme.red : Theme.muted2))
                            .frame(width: 7, height: 7)
                        if model.mcpRunning {
                            Text("Listening on http://127.0.0.1:\(model.mcpActivePort)/mcp")
                                .font(.caption).foregroundStyle(Theme.body)
                                .textSelection(.enabled)
                        } else if let err = model.mcpError {
                            Text("Failed to start: \(err)").font(.caption).foregroundStyle(Theme.red)
                        } else {
                            Text("Off. Only tools on this Mac with your Bearer token can connect.")
                                .font(.caption).foregroundStyle(Theme.muted)
                        }
                    }
                    Toggle("Allow AI tools to create and update drafts", isOn: $prefs.mcpAllowDrafts)
                        .font(.callout)
                        .disabled(!prefs.mcpEnabled)
                    Text("Threads are read in AI-safe Markdown (hidden text and quoted replies stripped). Copy any thread ID (⇧⌘C) or message ID (⌥⌘C) and hand it to your AI tool to read the whole thread. Drafts are saved to Drafts for your review — Mailer never sends mail automatically.")
                        .font(.caption).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.accounts.count > 1 {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Accessible accounts").font(.captionStrong).foregroundStyle(Theme.muted)
                            ForEach(model.accounts) { account in
                                Toggle(prefs.accountLabel(for: account.email), isOn: Binding(
                                    get: { prefs.isMCPAccountAllowed(account.email) },
                                    set: { prefs.setMCPAccountAllowed($0, for: account.email) }
                                ))
                                .font(.callout)
                                .disabled(!prefs.mcpEnabled)
                            }
                        }
                        .padding(.top, 2)
                    }
                    HStack(spacing: 10) {
                        Text("Port").font(.callout).foregroundStyle(Theme.muted)
                        TextField("41731", text: $mcpPortText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 84)
                            .disabled(!prefs.mcpEnabled)
                            .onSubmit { applyMCPPort() }
                        Spacer()
                        Button(mcpConfigCopied ? "Copied config" : "Copy MCP config") {
                            let token = MCPServer.currentToken()
                            let port = model.mcpActivePort > 0 ? model.mcpActivePort : prefs.mcpPort
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(MCPServer.clientConfigJSON(port: port, token: token), forType: .string)
                            mcpConfigCopied = true
                            Task {
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                mcpConfigCopied = false
                            }
                        }
                        .buttonStyle(QuietButtonStyle(height: 30, fullWidth: false))
                        Button("Regenerate token") {
                            _ = model.regenerateMCPToken()
                            mcpConfigCopied = false
                        }
                        .buttonStyle(QuietButtonStyle(height: 30, fullWidth: false))
                    }
                }
                .onAppear { mcpPortText = String(prefs.mcpPort) }
                .onChange(of: prefs.mcpEnabled) { _, _ in model.syncMCPServer() }

                section("Privacy") {
                    Toggle("Load remote images", isOn: $prefs.loadRemoteImages).font(.callout)
                    Text("Tracking pixels are removed before an email loads, so most senders can't tell when you opened it. Turn this off to block every remote image.")
                        .font(.caption).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Show photos from Contacts", isOn: $prefs.contactPhotos).font(.callout)
                    Text("Your own photo beside your accounts, and the people you know beside their mail, read from Contacts on this Mac. iCloud and Outlook offer no other source.")
                        .font(.caption).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Show company logos", isOn: $prefs.companyLogos).font(.callout)
                    Text("Logos are looked up through Google's favicon service, which sees the domain of each company that writes to you.")
                        .font(.caption).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .onChange(of: prefs.companyLogos) { _, on in
                    if on { Avatars.shared.forgetMisses() }
                }
                .onChange(of: prefs.contactPhotos) { _, on in
                    if on { Avatars.shared.requestContactsAccess() } else { Avatars.shared.forgetMisses() }
                }

                section("Updates") {
                    Toggle("Check for updates every hour", isOn: Binding(
                        get: { updatesChecked }, set: { updatesChecked = $0; Updates.shared.checksAutomatically = $0 }))
                        .font(.callout)
                    Toggle("Install updates when I quit Mailer", isOn: Binding(
                        get: { updatesInstalled }, set: { updatesInstalled = $0; Updates.shared.installsAutomatically = $0 }))
                        .font(.callout)
                    HStack {
                        Text("Version \(Updates.currentVersion)").font(.caption).foregroundStyle(Theme.muted)
                        Spacer()
                        Button("Check now") { Updates.shared.checkNow() }
                            .buttonStyle(QuietButtonStyle(height: 30, fullWidth: false))
                            .disabled(!Updates.shared.isRunning)
                    }
                }
                .onAppear {
                    updatesChecked = Updates.shared.checksAutomatically
                    updatesInstalled = Updates.shared.installsAutomatically
                }

                if let host = Telemetry.host {
                    section("Diagnostics") {
                        Toggle("Send errors, crashes and timings", isOn: $prefs.sendDiagnostics).font(.callout)
                        Text("Sent to \(host) to find and fix problems. Error messages and log lines can name your accounts and attachments; the text of your emails is not sent.")
                            .font(.caption).foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                section("General") {
                    Picker("Appearance", selection: $prefs.appearance) {
                        ForEach(Preferences.Appearance.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                    Toggle("Open Mailer at login, so mail and codes always arrive", isOn: $prefs.openAtLogin)
                        .font(.callout)
                }
            }
            .padding(28)
        }
        .frame(width: 560, height: 620)
        .task { model.refreshSignedOut() }
        .background(Theme.panel)
        .sheet(item: $importFor) { account in ImportSheet(model: model, account: account) }
        .sheet(item: $iCloudSheet) { request in ICloudSignInSheet(model: model, existing: request.existing) }
        .sheet(isPresented: $addingAccount) { AddAccountSheet(model: model) }
        .confirmationDialog("Remove \(removing?.email ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove account", role: .destructive) {
                if let removing { Task { await model.remove(removing) } }
            }
        } message: {
            Text("Its mail is deleted from this Mac and Mailer is signed out of it. Nothing changes in \(removing?.provider.title ?? "the account").")
        }
    }

    private func accountRow(_ a: Account) -> some View {
        HStack(spacing: 12) {
            AvatarView(email: a.email, name: a.displayName, account: a.email, picture: a.pictureURL, size: 32)
                .overlay(alignment: .bottomTrailing) { BadgeColourButton(account: a).offset(x: 5, y: 5) }
            VStack(alignment: .leading, spacing: 2) {
                TextField("Name", text: Binding(
                    get: { Preferences.shared.accountNames[a.email.lowercased()] ?? "" },
                    set: { Preferences.shared.setAccountName($0, for: a.email) }
                ), prompt: Text(a.displayName))
                .textFieldStyle(.plain).font(.calloutStrong).foregroundStyle(Theme.ink)
                .help("Rename this account in Mailer, e.g. Work or School. People you write to still see your name.")
                .accessibilityLabel("Name for \(a.email)")
                Text(sendAsLine(a)).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                if let p = model.importProgress[a.email] {
                    Text(p.total == 0 ? "Finding older mail…" : "Importing \(p.done) of \(p.total)").font(.caption).foregroundStyle(Theme.accent)
                }
                if model.signedOut.contains(a.email) {
                    Text("Signed out. Mail isn't syncing.").font(.caption).foregroundStyle(Theme.red)
                } else if lacksContactAccess(a) {
                    Button(model.addingAccount ? "Waiting for Microsoft…" : "Sign in again to suggest your Outlook contacts") {
                        Task { _ = await model.connectMicrosoft(existing: a) }
                    }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(Theme.accent)
                    .disabled(model.addingAccount)
                    .help("To and Cc then suggest your Outlook contacts and the people you write to most.")
                }
            }
            Spacer()
            if model.signedOut.contains(a.email), a.provider == .microsoft {
                Button(model.addingAccount ? "Waiting for Microsoft…" : "Sign in again") {
                    Task { _ = await model.connectMicrosoft(existing: a) }
                }
                .buttonStyle(.plain).font(.calloutStrong).foregroundStyle(Theme.accent)
                .disabled(model.addingAccount || !MicrosoftAuth.isConfigured)
            } else if model.signedOut.contains(a.email), a.provider == .icloud {
                Button("Sign in again") { iCloudSheet = ICloudSheetRequest(existing: a) }
                    .buttonStyle(.plain).font(.calloutStrong).foregroundStyle(Theme.accent)
                    .disabled(model.addingAccount)
            } else if model.signedOut.contains(a.email) {
                Button(model.addingAccount ? "Waiting for Google…" : "Sign in again") { Task { await model.signInAgain(a) } }
                    .buttonStyle(.plain).font(.calloutStrong).foregroundStyle(Theme.accent)
                    .disabled(model.addingAccount || !Config.isConfigured)
            } else {
                Button("Import older mail") { importFor = a }
                    .buttonStyle(.plain).font(.calloutStrong).foregroundStyle(Theme.accent)
                    .disabled(model.importProgress[a.email] != nil)
            }
            IconButton(icon: .logout, help: "Remove account") { removing = a }
        }
        .padding(.horizontal, 12)
        .frame(height: 64)
    }

    private func applyMCPPort() {
        if let parsed = UInt16(mcpPortText.trimmingCharacters(in: .whitespaces)), parsed >= 1024 {
            if prefs.mcpPort != parsed {
                prefs.mcpPort = parsed
                model.syncMCPServer()
            }
        } else {
            mcpPortText = String(prefs.mcpPort)
        }
    }

    /// An Outlook account signed in before Mailer asked to read contacts.
    private func lacksContactAccess(_ a: Account) -> Bool {
        a.provider == .microsoft && MicrosoftAuth.isConfigured && MicrosoftAuth.grantedContactScopes(a.email).isEmpty
    }

    private func sendAsLine(_ a: Account) -> String {
        let extra = a.sendAs.map(\.email).filter { $0 != a.email }
        return extra.isEmpty ? a.email : "\(a.email) · sends as \(extra.joined(separator: ", "))"
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.ui(13, .semibold)).foregroundStyle(Theme.muted)
            content()
        }
    }
}

/// "Import older emails?" for an account that is already connected.
struct ImportSheet: View {
    let model: AppModel
    let account: Account
    @State private var range: AppModel.ImportRange = .month
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import older emails").font(.ui(17, .semibold)).foregroundStyle(Theme.ink)
            Text("For \(account.email). It runs in the background; new mail keeps arriving meanwhile, and mail already on this Mac is skipped.")
                .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 6) {
                ForEach(AppModel.ImportRange.allCases.filter { $0 != .none }) { option in
                    ImportOption(title: option.title, detail: "", selected: range == option) { range = option }
                }
            }
            HStack {
                Button("Not now") { dismiss() }.buttonStyle(QuietButtonStyle(height: 34))
                Button("Import") { model.startImport(account.email, range: range); dismiss() }
                    .buttonStyle(AccentButtonStyle(height: 34))
                    .keyboardShortcut(.return, modifiers: [])
            }
        }
        .padding(24)
        .frame(width: 400)
    }
}

/// An account's badge in Settings. Clicking it picks the colour the badge is
/// drawn in everywhere, so accounts with the same service look different.
private struct BadgeColourButton: View {
    let account: Account
    @State private var picking = false
    @State private var hovering = false

    var body: some View {
        Button { picking = true } label: {
            ProviderBadge(provider: account.provider, hue: Preferences.shared.badgeHue(for: account.email), size: 18)
                .scaleEffect(hovering ? 1.12 : 1)
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Badge colour")
        .accessibilityLabel("Badge colour for \(account.email)")
        .popover(isPresented: $picking, arrowEdge: .bottom) { BadgeColourPicker(account: account) }
    }
}

private struct BadgeColourPicker: View {
    let account: Account

    var body: some View {
        let chosen = Preferences.shared.badgeHue(for: account.email)
        VStack(alignment: .leading, spacing: 10) {
            Text("Badge colour").font(.calloutStrong).foregroundStyle(Theme.ink)
            HStack(spacing: 8) {
                swatch(nil, selected: chosen == nil, help: "\(account.provider.title)'s own colour")
                Divider().frame(height: 20)
                ForEach(Theme.Hue.allCases, id: \.self) { hue in
                    swatch(hue, selected: chosen == hue, help: hue.rawValue.capitalized)
                }
            }
        }
        .padding(14)
    }

    private func swatch(_ hue: Theme.Hue?, selected: Bool, help: String) -> some View {
        Button { Preferences.shared.setBadgeHue(hue, for: account.email) } label: {
            ProviderBadge(provider: account.provider, hue: hue, size: 22)
                .padding(3)
                .overlay(Circle().strokeBorder(selected ? Theme.accent : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
