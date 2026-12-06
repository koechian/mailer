import AppKit
import SwiftUI
import XCTest
@testable import Mailer

/// The To and Cc field: the editor on its own, then the row hosted in a real
/// window and driven through AppKit's field editor and mouse events, the way
/// the keyboard and trackpad drive it.
@MainActor
final class RecipientFieldTests: XCTestCase {

    private let me = "me@x.com"
    private var window: NSWindow?

    override func tearDown() {
        window?.close()
        window = nil
        super.tearDown()
    }

    private func store() -> Store {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("mailer-field-test-\(UUID()).sqlite").path
        let store = Store(path: path)
        let sent = ["Ana Díaz <ana@figma.com>", "Andrew Kim <andrew@kim.dev>"].enumerated().map { i, to in
            FetchedMessage(remoteID: "s\(i)", message: Message(
                id: "", account: me, threadID: "s\(i)", date: Date().addingTimeInterval(Double(-i) * 60),
                fromName: "Me", fromEmail: me, to: [to], cc: [], replyTo: nil, subject: "Hi", snippet: "",
                bodyText: "", bodyHTML: nil, state: MailState(roles: [.sent]), attachments: [], category: .people,
                verified: true, messageIDHeader: nil, references: nil, listUnsubscribe: nil))
        }
        store.ingest(sent)
        return store
    }

    // MARK: The editor

    func testCommasPastesAndReturnMakeChips() {
        let editor = RecipientEditor(store: store())
        editor.load("rico@figma.com,Ana <ana@figma.com>")
        XCTAssertEqual(editor.recipients, ["rico@figma.com", "Ana <ana@figma.com>"])
        XCTAssertEqual(editor.text, "rico@figma.com, Ana <ana@figma.com>")

        editor.type("bob@x.com,", account: me)
        XCTAssertEqual(editor.recipients.last, "bob@x.com", "a comma finishes a recipient")
        XCTAssertEqual(editor.typing, "")

        editor.type("a@x.com; b@y.com, wan", account: me)
        XCTAssertEqual(Array(editor.recipients.suffix(2)), ["a@x.com", "b@y.com"], "a pasted list is one chip each")
        XCTAssertEqual(editor.typing, "wan")
        XCTAssertEqual(editor.text, "rico@figma.com, Ana <ana@figma.com>, bob@x.com, a@x.com, b@y.com, wan",
                       "what is still typed is sent too")

        editor.commitTyping()
        XCTAssertEqual(editor.recipients.last, "wan")
        XCTAssertEqual(editor.typing, "")
    }

    func testBackspaceSelectsThenRemovesTheLastChip() {
        let editor = RecipientEditor(store: store())
        editor.load("a@x.com, b@y.com")
        XCTAssertTrue(editor.deleteBackward())
        XCTAssertEqual(editor.selected, 1)
        XCTAssertTrue(editor.capturesEscape, "Esc deselects rather than discarding the email")
        XCTAssertTrue(editor.deleteBackward())
        XCTAssertEqual(editor.recipients, ["a@x.com"])
        XCTAssertNil(editor.selected)

        editor.type("q", account: me)
        XCTAssertFalse(editor.deleteBackward(), "with text typed, Backspace edits the text")
        editor.type("", account: me)
        XCTAssertTrue(editor.deleteBackward())
        editor.type("x", account: me)
        XCTAssertNil(editor.selected, "typing drops the selection")
    }

    // MARK: Hosted

    /// The row in a window above the compose view's text editor, with the
    /// suggestion list drawn over it as in the compose view, and the input
    /// focused.
    private func host(_ editor: RecipientEditor) throws -> (RecipientTextField, NSTextView, NSWindow) {
        var body = "Hello there,\n\nThe numbers are attached."
        let root = VStack(spacing: 0) {
            RecipientRow(label: "To", editor: editor, account: me, organisation: ["x.com"]) { EmptyView() }
            SmartEditor(text: Binding(get: { body }, set: { body = $0 }))
        }
        .frame(width: 640, height: 480)
        .recipientSuggestions(account: me)
        let view = NSHostingView(rootView: root)
        // Never shown: nothing appears in front of whoever runs the tests.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        // Closing must not release it: ARC owns it.
        window.isReleasedWhenClosed = false
        window.contentView = view
        self.window = window
        view.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(Self.find(in: view))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editorView = try XCTUnwrap(field.currentEditor() as? NSTextView)
        return (field, editorView, window)
    }

    private static func find(in view: NSView) -> RecipientTextField? {
        if let field = view as? RecipientTextField { return field }
        return view.subviews.lazy.compactMap(find(in:)).first
    }

    private func type(_ s: String, _ editor: NSTextView) {
        editor.insertText(s, replacementRange: editor.selectedRange())
        settle()
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    func testArrowsMoveReturnTakesAndTheNextRecipientCanBeTyped() throws {
        let editor = RecipientEditor(store: store())
        let (field, text, _) = try host(editor)

        type("an", text)
        XCTAssertEqual(editor.suggestions.map(\.email), ["ana@figma.com", "andrew@kim.dev"])
        text.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(editor.highlighted, 1)
        text.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(editor.highlighted, 0, "wraps round")
        text.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(editor.highlighted, 1)

        text.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        settle()
        XCTAssertEqual(editor.recipients, ["Andrew Kim <andrew@kim.dev>"])
        XCTAssertEqual(field.stringValue, "", "the input is empty for the next recipient")
        XCTAssertTrue(field.currentEditor() === text, "the field keeps the keyboard")

        // Someone already chosen is not offered again; Tab takes a suggestion.
        type("an", text)
        XCTAssertEqual(editor.suggestions.map(\.email), ["ana@figma.com"])
        text.doCommand(by: #selector(NSResponder.insertTab(_:)))
        settle()
        XCTAssertEqual(editor.text, "Andrew Kim <andrew@kim.dev>, Ana Díaz <ana@figma.com>")

        // Return with an address typed and nothing suggested makes it a chip.
        type("zed@zed.org", text)
        XCTAssertFalse(editor.isShowing)
        text.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        settle()
        XCTAssertEqual(editor.recipients.last, "zed@zed.org")

        // A typed comma does too.
        type("kim@k.io,", text)
        XCTAssertEqual(editor.recipients.last, "kim@k.io")
        XCTAssertEqual(field.stringValue, "")
    }

    func testEscClosesTheListAndBackspaceRemovesChips() throws {
        let editor = RecipientEditor(store: store())
        editor.load("a@x.com")
        let (field, text, _) = try host(editor)

        type("ana", text)
        XCTAssertTrue(editor.isShowing)
        text.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(editor.isShowing)
        XCTAssertEqual(field.stringValue, "ana")

        text.selectAll(nil)
        text.deleteBackward(nil)
        settle()
        XCTAssertEqual(editor.typing, "")
        text.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(editor.selected, 0)
        text.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(editor.recipients, [])
    }

    func testKeysBehaveAsUsualWithNothingToDo() throws {
        let editor = RecipientEditor(store: store())
        let (field, text, _) = try host(editor)
        let coordinator = try XCTUnwrap(field.delegate as? RecipientInput.Coordinator)
        for selector in [#selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertNewline(_:)),
                         #selector(NSResponder.insertTab(_:)), #selector(NSResponder.cancelOperation(_:)),
                         #selector(NSResponder.deleteBackward(_:))] {
            XCTAssertFalse(coordinator.control(field, textView: text, doCommandBy: selector),
                           "\(selector) is left to the field")
        }
    }

    func testLeavingTheFieldMakesWhatIsTypedAChip() throws {
        let editor = RecipientEditor(store: store())
        let (field, text, window) = try host(editor)
        type("zed@zed.org", text)
        window.makeFirstResponder(nil)
        settle()
        XCTAssertEqual(editor.recipients, ["zed@zed.org"])
        XCTAssertEqual(field.stringValue, "")
    }

    /// A click is not something a test process in the background can make
    /// SwiftUI act on, so this checks the two things that decide whether one
    /// works: it reaches the list rather than the text editor beneath, and
    /// it cannot take the keyboard from the field (which would make the
    /// typed "kim" a chip before the click lands).
    func testAClickOnASuggestionReachesTheListAndLeavesTheKeyboard() throws {
        let editor = RecipientEditor(store: store())
        let (field, text, window) = try host(editor)
        type("kim", text)
        XCTAssertEqual(editor.suggestions.map(\.email), ["andrew@kim.dev"])

        // The first row: the list's top is 6 pt under the 28 pt input, and
        // the row is 52 pt tall below 6 pt of padding. Beside the list, at
        // the same height, is the text editor.
        let input = field.convert(field.bounds, to: nil)
        let rowY = input.midY - RecipientChip.height / 2 - 6 - 6 - 26
        let content = try XCTUnwrap(window.contentView)
        let frame = try XCTUnwrap(content.superview)
        let overList = content.hitTest(frame.convert(NSPoint(x: input.minX + 100, y: rowY), from: nil))
        let besideList = content.hitTest(frame.convert(NSPoint(x: 620, y: rowY), from: nil))
        XCTAssertTrue(overList === content, "SwiftUI takes the click, so the row's tap runs")
        XCTAssertTrue(besideList is GhostTextView, "the check can tell the editor from the list")
        XCTAssertFalse(content.acceptsFirstResponder, "a click in SwiftUI content leaves the field focused")

        // What the row's tap does.
        editor.accept(0)
        settle()
        XCTAssertEqual(editor.recipients, ["Andrew Kim <andrew@kim.dev>"])
        XCTAssertEqual(field.stringValue, "")
        XCTAssertTrue(field.currentEditor() === text, "the field still has the keyboard")
    }
}
