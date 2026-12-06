import AppKit
import SwiftUI

/// One To or Cc field: the recipients already chosen, drawn as chips, the
/// text being typed after them, and suggestions for it from the sending
/// account's contacts (`Store.contacts`).
///
/// The draft keeps the field as text (`text`): the chips, then whatever is
/// still being typed, separated by commas, so an address typed without a
/// comma is still sent.
@MainActor
@Observable
final class RecipientEditor {
    static let limit = 8

    @ObservationIgnored private let store: Store
    private(set) var recipients: [String] = []
    private(set) var typing = ""
    /// The chip Backspace selected; the next Backspace removes it.
    private(set) var selected: Int?
    private(set) var suggestions: [Contact] = []
    private(set) var highlighted = 0

    init(store: Store = .shared) { self.store = store }

    var text: String { (recipients + (query.isEmpty ? [] : [query])).joined(separator: ", ") }
    var query: String { typing.trimmingCharacters(in: .whitespaces) }
    var isShowing: Bool { !suggestions.isEmpty }
    /// Esc has something to close here, so it must not discard the email.
    var capturesEscape: Bool { isShowing || selected != nil }

    /// Starts from a draft's field: every recipient in it becomes a chip.
    func load(_ text: String) {
        recipients = Draft.split(text)
        typing = ""
        selected = nil
        dismiss()
    }

    /// The input's new text. Everything before a separator becomes chips,
    /// so typing a comma finishes a recipient and a pasted list becomes one
    /// chip each.
    func type(_ text: String, account: String) {
        selected = nil
        var parts = text.split(omittingEmptySubsequences: false, whereSeparator: { RecipientEditor.separators.contains($0) })
        let rest = parts.removeLast()
        recipients += parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        typing = String(rest.drop(while: \.isWhitespace))
        suggest(account: account)
    }

    /// What is typed becomes a chip (Return, or leaving the field).
    func commitTyping() {
        if !query.isEmpty { recipients.append(query) }
        typing = ""
        dismiss()
    }

    /// Suggestion `index` (the highlighted one by default) becomes a chip in
    /// place of what is typed. False when there is no such suggestion.
    @discardableResult
    func accept(_ index: Int? = nil) -> Bool {
        let index = index ?? highlighted
        guard suggestions.indices.contains(index) else { return false }
        recipients.append(suggestions[index].fieldText)
        typing = ""
        dismiss()
        return true
    }

    func remove(at index: Int) {
        guard recipients.indices.contains(index) else { return }
        recipients.remove(at: index)
        selected = nil
    }

    /// Backspace with nothing typed: selects the last chip, or removes the
    /// one already selected. False when there is nothing to do.
    func deleteBackward() -> Bool {
        guard typing.isEmpty, !recipients.isEmpty else { return false }
        if let selected { remove(at: selected) } else { selected = recipients.count - 1 }
        return true
    }

    func deselect() { selected = nil }

    func move(_ delta: Int) {
        guard isShowing else { return }
        highlighted = (highlighted + delta + suggestions.count) % suggestions.count
    }

    func highlight(_ index: Int) {
        if suggestions.indices.contains(index) { highlighted = index }
    }

    func dismiss() {
        suggestions = []
        highlighted = 0
    }

    private func suggest(account: String) {
        guard !query.isEmpty else { return dismiss() }
        let entered = Set(recipients.map { MessageParser.splitAddress($0).1.lowercased() })
        let found = store.contacts(matching: query, account: account, limit: Self.limit + entered.count)
        suggestions = Array(found.filter { !entered.contains($0.email) }.prefix(Self.limit))
        highlighted = 0
    }

    private static let separators: Set<Character> = [",", ";", "\n"]
}

// MARK: - The row

/// A To or Cc row: its label, the chips and the input wrapping onto as many
/// lines as they need, and anything trailing (the Cc button). The
/// suggestion list is drawn by `recipientSuggestions(account:)` on a view
/// around it, so it can float over the rows below.
struct RecipientRow<Trailing: View>: View {
    let label: String
    let editor: RecipientEditor
    /// The sending account.
    let account: String
    let organisation: Set<String>
    var focusOnAppear = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        let showing = editor.isShowing
        HStack(alignment: .top, spacing: 10) {
            Text(label).font(.callout).foregroundStyle(Theme.muted)
                .frame(width: 56, height: RecipientChip.height, alignment: .leading)
            RecipientFlow {
                ForEach(Array(editor.recipients.enumerated()), id: \.offset) { index, raw in
                    RecipientChip(raw: raw, account: account,
                                  outside: RecipientDomains.isOutside(MessageParser.splitAddress(raw).1, organisation: organisation),
                                  selected: editor.selected == index) { editor.remove(at: index) }
                }
                RecipientInput(typing: editor.typing, editor: editor, account: account, focusOnAppear: focusOnAppear)
                    .frame(height: RecipientChip.height)
                    .anchorPreference(key: RecipientInputAnchor.self, value: .bounds) { bounds in
                        showing ? [RecipientInputAnchor.Input(editor: editor, bounds: bounds)] : []
                    }
            }
            trailing().frame(height: RecipientChip.height)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .frame(minHeight: 46)
    }
}

/// One chosen recipient: photo, name (the address when there is none) and
/// a button to remove it. Amber when outside the organisation, red when it
/// is not an address, blue when Backspace has selected it.
struct RecipientChip: View {
    static let height: CGFloat = 28

    let raw: String
    let account: String
    let outside: Bool
    let selected: Bool
    let remove: () -> Void

    var body: some View {
        let (name, email) = MessageParser.splitAddress(raw)
        let style = style(email)
        HStack(spacing: 6) {
            AvatarView(email: email, name: name, account: account, size: 22)
            Text(name.isEmpty ? email : name).font(.callout).foregroundStyle(Theme.ink).lineLimit(1)
            Button(action: remove) { IconView(.close, size: 11).foregroundStyle(Theme.muted) }
                .buttonStyle(.plain)
                .help("Remove")
        }
        .padding(.leading, 3)
        .padding(.trailing, 9)
        .frame(height: Self.height)
        .background(Capsule(style: .circular).fill(style.fill))
        .overlay(Capsule(style: .circular).strokeBorder(style.line))
        .help(email)
    }

    private func style(_ email: String) -> (fill: Color, line: Color) {
        if selected { return (Theme.accentTint, Theme.accent) }
        if ContactHarvest.normalisedAddress(email) == nil { return (Theme.invalidFill, Theme.red) }
        if outside { return (Theme.outsideFill, Theme.outsideLine) }
        return (Theme.card, Theme.muted2.opacity(0.5))
    }
}

/// Chips in rows, wrapping as needed. The last view, the text input, takes
/// what is left of the last row, or a row of its own when less than
/// `inputMinWidth` is left.
struct RecipientFlow: Layout {
    var spacing: CGFloat = 6
    var inputMinWidth: CGFloat = 120

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        let frames = arrange(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        var origin = CGPoint.zero
        var rowHeight: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let isInput = index == subviews.count - 1
            let natural = subview.sizeThatFits(.unspecified)
            let needed = isInput ? inputMinWidth : min(natural.width, width)
            if origin.x > 0, origin.x + needed > width {
                origin = CGPoint(x: 0, y: origin.y + rowHeight + spacing)
                rowHeight = 0
            }
            let size = CGSize(width: isInput ? width - origin.x : needed, height: natural.height)
            frames.append(CGRect(origin: origin, size: size))
            origin.x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return frames
    }
}

// MARK: - The input

/// The text input after the chips. An AppKit text field rather than
/// SwiftUI's, so that while suggestions are showing ↑ and ↓ move through
/// them, Return or Tab takes one and Esc closes them, and Backspace with
/// nothing typed can select and remove a chip; otherwise every key does
/// what it always does. Return with an address typed makes it a chip, and
/// so does leaving the field.
struct RecipientInput: NSViewRepresentable {
    /// `editor.typing`, passed in so a change to it updates the field.
    let typing: String
    let editor: RecipientEditor
    let account: String
    var focusOnAppear = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> RecipientTextField {
        let field = RecipientTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = NSColor(Theme.ink)
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        // Addresses are not words: no macOS completion menu over ours.
        field.isAutomaticTextCompletionEnabled = false
        field.stringValue = typing
        field.delegate = context.coordinator
        field.wantsFocusOnWindow = focusOnAppear
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: RecipientTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != typing { field.stringValue = typing }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: RecipientInput
        weak var field: RecipientTextField?

        init(_ parent: RecipientInput) { self.parent = parent }

        private var editor: RecipientEditor { parent.editor }

        func controlTextDidChange(_ notification: Notification) {
            guard let field else { return }
            editor.type(field.stringValue, account: parent.account)
            if field.stringValue != editor.typing { field.stringValue = editor.typing }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            editor.commitTyping()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)): return move(1)
            case #selector(NSResponder.moveUp(_:)): return move(-1)
            case #selector(NSResponder.insertNewline(_:)): return acceptOrCommit()
            case #selector(NSResponder.insertTab(_:)): return editor.accept()
            case #selector(NSResponder.cancelOperation(_:)): return close()
            case #selector(NSResponder.deleteBackward(_:)): return editor.deleteBackward()
            default: return false
            }
        }

        private func move(_ delta: Int) -> Bool {
            guard editor.isShowing else { return false }
            editor.move(delta)
            return true
        }

        private func acceptOrCommit() -> Bool {
            if editor.accept() { return true }
            guard !editor.query.isEmpty else { return false }
            editor.commitTyping()
            return true
        }

        private func close() -> Bool {
            if editor.isShowing { editor.dismiss(); return true }
            guard editor.selected != nil else { return false }
            editor.deselect()
            return true
        }
    }
}

final class RecipientTextField: NSTextField {
    /// Set before the field is in a window; it takes focus once it is.
    var wantsFocusOnWindow = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard wantsFocusOnWindow, let window else { return }
        wantsFocusOnWindow = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            window.makeFirstResponder(self)
        }
    }
}

// MARK: - Suggestions

/// Where the input with suggestions open is, for placing the list under it.
struct RecipientInputAnchor: PreferenceKey {
    struct Input: Equatable {
        let editor: RecipientEditor
        let bounds: Anchor<CGRect>

        nonisolated static func == (a: Input, b: Input) -> Bool { a.editor === b.editor && a.bounds == b.bounds }
    }

    static let defaultValue: [Input] = []

    static func reduce(value: inout [Input], nextValue: () -> [Input]) {
        value += nextValue()
    }
}

extension View {
    /// Draws the suggestion list of whichever `RecipientRow` inside has one
    /// open, under its text and over everything else here.
    func recipientSuggestions(account: String) -> some View {
        overlayPreferenceValue(RecipientInputAnchor.self) { inputs in
            GeometryReader { proxy in
                if let input = inputs.first {
                    let rect = proxy[input.bounds]
                    let x = min(max(rect.minX - RecipientSuggestions.inset, 8), proxy.size.width - RecipientSuggestions.width - 8)
                    RecipientSuggestions(editor: input.editor, account: account)
                        .offset(x: x, y: rect.maxY + 6)
                }
            }
        }
    }
}

/// The list under the text being typed: each match's photo, name and
/// address, with the typed words in bold. Click one, or move with ↑ ↓ and
/// press Return or Tab.
struct RecipientSuggestions: View {
    static let width: CGFloat = 420
    /// From the list's edge to the photos, which line up with the typed text.
    static let inset: CGFloat = 16

    let editor: RecipientEditor
    let account: String

    var body: some View {
        let terms = ContactSearch.terms(editor.query)
        VStack(spacing: 0) {
            ForEach(Array(editor.suggestions.enumerated()), id: \.element.id) { index, contact in
                row(contact, terms: terms, highlighted: index == editor.highlighted)
                    .contentShape(Rectangle())
                    .onHover { inside in if inside { editor.highlight(index) } }
                    .onTapGesture { editor.accept(index) }
            }
        }
        .padding(.vertical, 6)
        .frame(width: Self.width, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(Theme.line))
        .shadow(color: .black.opacity(0.16), radius: 16, y: 6)
    }

    private func row(_ contact: Contact, terms: [String], highlighted: Bool) -> some View {
        HStack(spacing: 12) {
            AvatarView(email: contact.email, name: contact.name, account: account, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.bold(contact.name.isEmpty ? contact.email : contact.name, terms: terms, color: Theme.ink))
                    .font(.callout).lineLimit(1)
                if !contact.name.isEmpty {
                    Text(Self.bold(contact.email, terms: terms, color: Theme.muted)).font(.caption).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.inset)
        .frame(height: 52)
        .background(highlighted ? Theme.fill : Color.clear)
    }

    /// `text` with the typed words in semibold ink.
    static func bold(_ text: String, terms: [String], color: Color) -> AttributedString {
        var out = AttributedString(text)
        out.foregroundColor = color
        for match in ContactSearch.matches(in: text, terms: terms) {
            guard let range = Range(match, in: out) else { continue }
            out[range].inlinePresentationIntent = .stronglyEmphasized
            out[range].foregroundColor = Theme.ink
        }
        return out
    }
}
