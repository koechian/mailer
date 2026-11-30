import AppKit
import Observation
import ServiceManagement

/// The handful of settings Mailer has. Stored in UserDefaults.
@MainActor
@Observable
final class Preferences {
    static let shared = Preferences()

    enum Notify: String, CaseIterable, Identifiable {
        case all, people, none
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "All new mail"
            case .people: "Only people"
            case .none: "Only codes"
            }
        }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var nsAppearance: NSAppearance? {
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }
    }

    var appearance: Appearance {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "appearance")
            NSApp.appearance = appearance.nsAppearance
        }
    }

    var notify: Notify {
        didSet { UserDefaults.standard.set(notify.rawValue, forKey: "notify") }
    }
    /// Off by default: a code is copied when you press Copy code.
    var autoCopyCodes: Bool {
        didSet { UserDefaults.standard.set(autoCopyCodes, forKey: "autoCopyCodes") }
    }
    /// Writing help, all on this Mac (Writer.swift).
    var suggestReplies: Bool { didSet { UserDefaults.standard.set(suggestReplies, forKey: "suggestReplies") } }
    var ghostText: Bool { didSet { UserDefaults.standard.set(ghostText, forKey: "ghostText") } }
    var fixGrammar: Bool { didSet { UserDefaults.standard.set(fixGrammar, forKey: "fixGrammar") } }

    /// Local MCP server (Core/MCP/MCPServer.swift). Off by default until turned on in Settings.
    var mcpEnabled: Bool { didSet { UserDefaults.standard.set(mcpEnabled, forKey: "mcpEnabled") } }
    var mcpAllowDrafts: Bool { didSet { UserDefaults.standard.set(mcpAllowDrafts, forKey: "mcpAllowDrafts") } }
    var mcpPort: UInt16 { didSet { UserDefaults.standard.set(Int(mcpPort), forKey: "mcpPort") } }
    /// Lowercased account addresses excluded from MCP access.
    private(set) var mcpDisabledAccounts: Set<String> {
        didSet { UserDefaults.standard.set(Array(mcpDisabledAccounts).sorted(), forKey: "mcpDisabledAccounts") }
    }

    func isMCPAccountAllowed(_ account: String) -> Bool {
        !mcpDisabledAccounts.contains(account.lowercased())
    }

    func setMCPAccountAllowed(_ allowed: Bool, for account: String) {
        let lower = account.lowercased()
        if allowed { mcpDisabledAccounts.remove(lower) } else { mcpDisabledAccounts.insert(lower) }
    }

    /// On by default: email loads in full, with its tracking images removed
    /// first (TrackingImageFilter). Off blocks every remote image and style.
    var loadRemoteImages: Bool {
        didSet { UserDefaults.standard.set(loadRemoteImages, forKey: "loadRemoteImages") }
    }

    /// Off by default: a company logo is looked up through Google's favicon
    /// service, which then learns the domain of everyone who writes to you.
    var companyLogos: Bool {
        didSet { UserDefaults.standard.set(companyLogos, forKey: "companyLogos") }
    }

    /// On by default: photos from Contacts on this Mac, read locally. iCloud
    /// offers no other way to show your own picture or the people you know.
    var contactPhotos: Bool {
        didSet { UserDefaults.standard.set(contactPhotos, forKey: "contactPhotos") }
    }

    /// The colour each account's badge is drawn in, by address, when the
    /// owner has chosen one instead of the service's own colour.
    private(set) var badgeColours: [String: String] {
        didSet { UserDefaults.standard.set(badgeColours, forKey: "badgeColours") }
    }

    func badgeHue(for account: String) -> Theme.Hue? {
        badgeColours[account.lowercased()].flatMap(Theme.Hue.init(rawValue:))
    }

    /// Nil goes back to the service's own colour.
    func setBadgeHue(_ hue: Theme.Hue?, for account: String) {
        badgeColours[account.lowercased()] = hue?.rawValue
    }

    /// The owner's own name for each account, by address ("Work", "School").
    private(set) var accountNames: [String: String] {
        didSet { UserDefaults.standard.set(accountNames, forKey: "accountNames") }
    }

    /// The account's name if the owner gave it one, otherwise its address.
    func accountLabel(for account: String) -> String {
        accountNames[account.lowercased()]?.trimmingCharacters(in: .whitespaces) ?? account
    }

    /// A blank name goes back to the address. Stored untrimmed so a space
    /// typed between words in Settings survives the keystroke.
    func setAccountName(_ name: String, for account: String) {
        accountNames[account.lowercased()] = name.trimmingCharacters(in: .whitespaces).isEmpty ? nil : name
    }

    /// Off by default: errors, crashes, hangs and timings go to the
    /// GlitchTip address built into this copy of Mailer (Telemetry).
    var sendDiagnostics: Bool {
        didSet {
            UserDefaults.standard.set(sendDiagnostics, forKey: "sendDiagnostics")
            Telemetry.apply(enabled: sendDiagnostics)
        }
    }

    var onboarded: Bool {
        didSet { UserDefaults.standard.set(onboarded, forKey: "onboarded") }
    }
    var openAtLogin: Bool {
        didSet {
            if openAtLogin { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
        }
    }

    private init() {
        let d = UserDefaults.standard
        // Light by default, like the reference screens; System and Dark in Settings.
        appearance = Appearance(rawValue: d.string(forKey: "appearance") ?? "") ?? .light
        notify = Notify(rawValue: d.string(forKey: "notify") ?? "") ?? .all
        autoCopyCodes = d.bool(forKey: "autoCopyCodes")
        onboarded = d.bool(forKey: "onboarded")
        loadRemoteImages = d.object(forKey: "loadRemoteImages") as? Bool ?? true
        companyLogos = d.bool(forKey: "companyLogos")
        contactPhotos = d.object(forKey: "contactPhotos") as? Bool ?? true
        badgeColours = d.dictionary(forKey: "badgeColours") as? [String: String] ?? [:]
        accountNames = d.dictionary(forKey: "accountNames") as? [String: String] ?? [:]
        sendDiagnostics = d.bool(forKey: "sendDiagnostics")
        suggestReplies = d.object(forKey: "suggestReplies") as? Bool ?? true
        ghostText = d.object(forKey: "ghostText") as? Bool ?? true
        fixGrammar = d.object(forKey: "fixGrammar") as? Bool ?? true
        mcpEnabled = d.bool(forKey: "mcpEnabled")
        mcpAllowDrafts = d.object(forKey: "mcpAllowDrafts") as? Bool ?? true
        let savedPort = d.integer(forKey: "mcpPort")
        mcpPort = (1024...65535).contains(savedPort) ? UInt16(savedPort) : MCPServer.defaultPort
        mcpDisabledAccounts = Set((d.stringArray(forKey: "mcpDisabledAccounts") ?? []).map { $0.lowercased() })
        openAtLogin = SMAppService.mainApp.status == .enabled
    }
}
