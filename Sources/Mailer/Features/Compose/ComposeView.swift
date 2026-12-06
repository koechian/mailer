import SwiftUI
import UniformTypeIdentifiers

/// Writing a message, in the reader card's place (Notion Mail does the same):
/// From (any account or "Send mail as" address), To, Cc, Subject, the text,
/// and Send — which waits five seconds so Undo can take it back. To and Cc
/// hold their recipients as chips and suggest the sending account's
/// contacts as you type.
struct ComposeView: View {
    let model: AppModel
    @State var draft: Draft
    @State private var showCc = false
    @State private var focusCcOnAppear = false
    @State private var toEditor = RecipientEditor()
    @State private var ccEditor = RecipientEditor()
    @State private var mode: EditorMode = .write
    @FocusState private var focus: Field?
    @Environment(\.colorScheme) private var scheme

    enum Field { case subject }
    enum EditorMode: String, CaseIterable {
        case write = "Write"
        case split = "Split"
        case preview = "Preview"
    }

    /// While a suggestion list is open or a chip is selected, Esc closes or
    /// deselects it instead of discarding the email.
    private var discardShortcut: KeyboardShortcut? {
        toEditor.capturesEscape || ccEditor.capturesEscape ? nil : KeyboardShortcut(.escape, modifiers: [])
    }

    /// The sending account's own domains, for marking recipients outside it.
    private var organisation: Set<String> {
        model.account(draft.account).map(RecipientDomains.organisation(of:)) ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(title).font(.bodyStrong).foregroundStyle(Theme.ink)
                Spacer()
                modePicker
                IconButton(icon: .close, help: "Discard (Esc)") { model.composing = nil }
                    .keyboardShortcut(discardShortcut)
            }
            .padding(.horizontal, 20)
            .frame(height: 58)
            Hairline()

            fromRow
            Hairline().padding(.leading, 20)
            RecipientRow(label: "To", editor: toEditor, account: draft.account, organisation: organisation,
                         focusOnAppear: draft.to.isEmpty) {
                if !showCc {
                    Button("Cc") { focusCcOnAppear = true; showCc = true }
                        .buttonStyle(.plain).font(.calloutStrong).foregroundStyle(Theme.muted)
                }
            }
            if showCc {
                Hairline().padding(.leading, 20)
                RecipientRow(label: "Cc", editor: ccEditor, account: draft.account, organisation: organisation,
                             focusOnAppear: focusCcOnAppear) { EmptyView() }
            }
            Hairline().padding(.leading, 20)
            field("Subject", text: $draft.subject, focus: .subject) { EmptyView() }
            Hairline()

            editorArea

            if !draft.attachments.isEmpty {
                FlowLayout(spacing: 8, lineSpacing: 8, maxLines: 4) {
                    ForEach(draft.attachments, id: \.self) { url in
                        HStack(spacing: 6) {
                            IconView(.attachment, size: 13).foregroundStyle(Theme.muted)
                            Text(url.lastPathComponent).font(.callout).foregroundStyle(Theme.ink).lineLimit(1)
                            Button { draft.attachments.removeAll { $0 == url } } label: {
                                IconView(.close, size: 12).foregroundStyle(Theme.muted)
                            }
                            .buttonStyle(.plain).help("Remove")
                        }
                        .padding(.horizontal, 10).frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Theme.fill))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }

            HStack(spacing: 8) {
                Button {
                    model.send(draft)
                } label: {
                    HStack(spacing: 7) { IconView(.sent, size: 15); Text("Send") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!draft.isSendable)
                .keyboardShortcut(.return, modifiers: .command)
                // Never a keyboard-focus target: the space bar must not be
                // able to send (it did once, 2026-11-12). ⌘↩ or a click only.
                .focusable(false)
                .help("Send (⌘↩)")
                IconButton(icon: .attachment, help: "Attach files") { attach() }
                Button("Save draft") { model.saveCurrentDraft(draft) }
                    .buttonStyle(QuietButtonStyle(height: 34, fullWidth: false))
                    .help("Save to Drafts")
                if draft.savedMessageID != nil {
                    IconButton(icon: .trash, help: "Delete draft", tint: Theme.red) { model.discardDraft(draft) }
                }
                Spacer()
                Text("Markdown · ⌘↩ to send").font(.caption).foregroundStyle(Theme.muted2)
            }
            // Send starts on the same line as the field labels above it.
            .padding(.horizontal, 20)
            .frame(height: 60)
        }
        .recipientSuggestions(account: draft.account)
        .onAppear {
            showCc = !draft.cc.isEmpty
            toEditor.load(draft.to)
            ccEditor.load(draft.cc)
            Task { await Writer.shared.warmUp() }
        }
        .onChange(of: draft) { _, d in model.composing = d }
        .onChange(of: toEditor.text) { _, text in draft.to = text }
        .onChange(of: ccEditor.text) { _, text in draft.cc = text }
        // Suggestions belong to the sending account.
        .onChange(of: draft.account) {
            toEditor.dismiss()
            ccEditor.dismiss()
        }
    }

    private var title: String {
        if draft.inReplyTo != nil { return "Reply" }
        if draft.subject.hasPrefix("Fwd:") { return "Forward" }
        return "New email"
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach(EditorMode.allCases, id: \.self) { m in
                let selected = mode == m
                Button {
                    mode = m
                } label: {
                    Text(m.rawValue)
                        .font(selected ? .captionStrong : .caption)
                        .foregroundStyle(selected ? Theme.ink : Theme.muted)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? Theme.card : .clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(selected ? Theme.ring : .clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.fill))
        .animation(Theme.Motion.fade, value: mode)
        .help("Switch between live Markdown editor, side-by-side preview, and full preview")
    }

    @ViewBuilder private var editorArea: some View {
        let replyingTo = draft.inReplyTo == nil ? nil : model.thread.last.map { Writer.newestPart(of: $0.bodyText) }
        HStack(spacing: 0) {
            if mode != .preview {
                SmartEditor(text: $draft.body, replyingTo: replyingTo, focusOnAppear: !draft.to.isEmpty)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if mode == .split {
                Rectangle().fill(Theme.line).frame(width: 1)
            }
            if mode != .write {
                previewPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private var previewPane: some View {
        if draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack {
                Text("Preview will appear here as you type.")
                    .font(.callout)
                    .foregroundStyle(Theme.muted2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let paper = scheme == .dark
            ComposePreviewView(html: ComposeMarkdown.html(draft.body))
                .clipShape(RoundedRectangle(cornerRadius: paper ? Theme.Radius.control : 0, style: .continuous))
                .padding(paper ? 12 : 0)
        }
    }

    private var fromRow: some View {
        HStack(spacing: 10) {
            Text("From").font(.callout).foregroundStyle(Theme.muted).frame(width: 56, alignment: .leading)
            Menu {
                ForEach(model.senders, id: \.from.email) { sender in
                    Button {
                        draft.account = sender.account
                        draft.from = sender.from
                    } label: {
                        Text(sender.from.name.isEmpty ? sender.from.email : "\(sender.from.name) <\(sender.from.email)>")
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    AvatarView(email: draft.from.email, name: draft.from.name, account: draft.account, size: 20)
                    Text(draft.from.name.isEmpty ? draft.from.email : "\(draft.from.name)  \(draft.from.email)")
                        .font(.callout).foregroundStyle(Theme.ink)
                    IconView(.chevronDown, size: 12).foregroundStyle(Theme.muted)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            Spacer()
        }
        .padding(.horizontal, 20)
        .frame(height: 46)
    }

    private func field<Trailing: View>(_ label: String, text: Binding<String>, focus f: Field, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.callout).foregroundStyle(Theme.muted).frame(width: 56, alignment: .leading)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .font(.callout)
                .foregroundStyle(Theme.ink)
                .focused($focus, equals: f)
            trailing()
        }
        .padding(.horizontal, 20)
        .frame(height: 46)
    }

    private func attach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { draft.attachments += panel.urls }
    }
}
