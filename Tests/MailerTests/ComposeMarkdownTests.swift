import XCTest
import AppKit
@testable import Mailer

final class ComposeMarkdownTests: XCTestCase {

    // MARK: - Inline emphasis & formatting

    func testBoldItalicBoldItalicAndStrikethrough() {
        let html = ComposeMarkdown.html("This is **bold**, *italic*, __also bold__, _also italic_, ***both***, and ~~gone~~.")
        XCTAssertTrue(html.contains("<strong>bold</strong>"), html)
        XCTAssertTrue(html.contains("<em>italic</em>"), html)
        XCTAssertTrue(html.contains("<strong>also bold</strong>"), html)
        XCTAssertTrue(html.contains("<em>also italic</em>"), html)
        XCTAssertTrue(html.contains("<strong><em>both</em></strong>"), html)
        XCTAssertTrue(html.contains("<del>gone</del>"), html)
    }

    func testNestedEmphasis() {
        let a = ComposeMarkdown.html("**bold with *italic* inside**")
        XCTAssertTrue(a.contains("<strong>bold with <em>italic</em> inside</strong>"), a)

        let b = ComposeMarkdown.html("*italic with **bold** inside*")
        XCTAssertTrue(b.contains("<em>italic with <strong>bold</strong> inside</em>"), b)

        let c = ComposeMarkdown.html("**bold *and italic***")
        XCTAssertTrue(c.contains("<strong>bold <em>and italic</em></strong>"), c)

        let d = ComposeMarkdown.html("*italic **and bold***")
        XCTAssertTrue(d.contains("<em>italic <strong>and bold</strong></em>"), d)
    }

    func testReportedEmailRendersEmphasisAndLineBreaks() {
        let body = """
        Hi Salome, Victor,

        *Root cause*
        Following the failover to OTP applied on 29 November, the biometric-only authorization setting was not restored.

        **Resolution**
        Biometrics was reinstated for all 6,272 facilities.

        Regards,
        Ian
        """
        let html = ComposeMarkdown.html(body)
        XCTAssertTrue(html.contains("<em>Root cause</em><br>Following the failover"), html)
        XCTAssertTrue(html.contains("<strong>Resolution</strong><br>Biometrics was reinstated"), html)
        XCTAssertTrue(html.contains("Regards,<br>Ian"), html)
        XCTAssertFalse(html.contains("*Root cause*"), html)
        XCTAssertFalse(html.contains("**Resolution**"), html)
    }

    func testIntrawordUnderscoresAndMathAsterisksAreNotEmphasis() {
        let html = ComposeMarkdown.html("Check biometric_only_flag and 2 * 3 * 4 = 24.")
        XCTAssertFalse(html.contains("<em>"), html)
        XCTAssertFalse(html.contains("<strong>"), html)
        XCTAssertTrue(html.contains("biometric_only_flag"), html)
        XCTAssertTrue(html.contains("2 * 3 * 4 = 24."), html)
    }

    func testBackslashEscapes() {
        let html = ComposeMarkdown.html(#"Use \*literal\* and \*\*not bold\*\*."#)
        XCTAssertFalse(html.contains("<em>"), html)
        XCTAssertFalse(html.contains("<strong>"), html)
        XCTAssertTrue(html.contains("*literal*"), html)
        XCTAssertTrue(html.contains("**not bold**"), html)
    }

    func testInlineCodeAndFencedCodeBlocks() {
        let md = """
        Run `*not italic*` or ``a `b` c``.

        ```swift
        let x = a < b && c > d
        ```
        """
        let html = ComposeMarkdown.html(md)
        XCTAssertTrue(html.contains("*not italic*</code>"), html)
        XCTAssertFalse(html.contains("<em>"), html)
        XCTAssertTrue(html.contains("a `b` c</code>"), html)
        XCTAssertTrue(html.contains("<pre "), html)
        XCTAssertTrue(html.contains("let x = a &lt; b &amp;&amp; c &gt; d"), html)
    }

    func testLinksAutolinksAndSafeSchemes() {
        let md = """
        See [our **docs**](https://example.com/a?x=1&y=2), <mailto:hi@example.com>, and https://example.com/path.
        Ignore [bad](javascript:alert(1)).
        """
        let html = ComposeMarkdown.html(md)
        XCTAssertTrue(html.contains(#"<a href="https://example.com/a?x=1&amp;y=2""#), html)
        XCTAssertTrue(html.contains("our <strong>docs</strong></a>"), html)
        XCTAssertTrue(html.contains(#"<a href="mailto:hi@example.com""#), html)
        XCTAssertTrue(html.contains(">hi@example.com</a>"), html)
        XCTAssertTrue(html.contains(#"<a href="https://example.com/path""#), html)
        XCTAssertFalse(html.contains(#"href="javascript:"#), html)
        XCTAssertTrue(html.contains("[bad](javascript:alert(1))"), html)
    }

    // MARK: - Block constructs

    func testHeadingsListsBlockquotesTablesAndRules() {
        let md = """
        # Summary
        ## Details

        - First item
          - Nested item
        - Second **bold** item

        1. Step one
        2. Step two

        > Quoted line
        > Second quoted line

        | Facility | Status |
        | --- | ---: |
        | Nairobi West | **Fixed** |

        ---

        ---------- Forwarded message ---------
        """
        let html = ComposeMarkdown.html(md)
        XCTAssertTrue(html.contains("<h1 "), html)
        XCTAssertTrue(html.contains("<h2 "), html)
        XCTAssertTrue(html.contains("<ul "), html)
        XCTAssertTrue(html.contains("Nested item"), html)
        XCTAssertTrue(html.contains("<ol "), html)
        XCTAssertTrue(html.contains("<blockquote "), html)
        XCTAssertTrue(html.contains("<table "), html)
        XCTAssertTrue(html.contains("text-align:right"), html)
        XCTAssertTrue(html.contains("<strong>Fixed</strong>"), html)
        XCTAssertTrue(html.contains("<hr "), html)
        XCTAssertTrue(html.contains("---------- Forwarded message ---------"), html)
    }

    func testEscapesRawHTMLAndAngleBracketAddresses() {
        let html = ComposeMarkdown.html("On Tue, Ian <ian@example.com> wrote:\n<script>alert(1)</script>")
        XCTAssertFalse(html.contains("<script>"), html)
        XCTAssertTrue(html.contains("&lt;ian@example.com&gt;"), html)
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"), html)
    }

    // MARK: - Outgoing MIME & draft round-trips

    func testDraftMIMESendsMultipartAlternativeWithRenderedHTML() throws {
        let draft = Draft(
            account: "me@example.com",
            from: SendAs(email: "me@example.com", name: "Ian", isDefault: true),
            to: "salome@example.com",
            subject: "Incident update",
            body: "*Root cause*\n**Fixed** now."
        )
        let raw = try draft.mime()
        let rawString = String(decoding: raw, as: UTF8.self)
        XCTAssertTrue(rawString.contains("Content-Type: multipart/alternative;"), rawString)
        XCTAssertTrue(rawString.contains("Content-Type: text/plain; charset=UTF-8"), rawString)
        XCTAssertTrue(rawString.contains("Content-Type: text/html; charset=UTF-8"), rawString)

        let parsed = MessageParser.parse(mime: raw, remoteID: "r1", threadID: "t1", state: MailState(roles: [.sent]),
                                         receivedAt: Date(), account: "me@example.com").message
        XCTAssertEqual(parsed.bodyText, "*Root cause*\r\n**Fixed** now.")
        let bodyHTML = try XCTUnwrap(parsed.bodyHTML)
        XCTAssertTrue(bodyHTML.contains("<em>Root cause</em><br><strong>Fixed</strong> now."), bodyHTML)
    }

    func testDraftMIMEWithAttachmentWrapsAlternativeInMixed() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("note-\(UUID()).txt")
        try Data("hello".utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let draft = Draft(
            account: "me@example.com",
            from: SendAs(email: "me@example.com", name: "Ian", isDefault: true),
            to: "salome@example.com",
            subject: "With file",
            body: "See **attached**.",
            attachments: [tmp]
        )
        let raw = try draft.mime()
        let parsed = MessageParser.parse(mime: raw, remoteID: "r2", threadID: "t2", state: MailState(roles: [.sent]),
                                         receivedAt: Date(), account: "me@example.com").message
        XCTAssertEqual(parsed.bodyText, "See **attached**.")
        XCTAssertTrue(parsed.bodyHTML?.contains("<strong>attached</strong>") == true)
        XCTAssertEqual(parsed.attachments.map(\.filename), [tmp.lastPathComponent])
    }

    func testMicrosoftDraftPayloadUsesHTMLWhenMarkdownPresent() {
        let plainDraft = Draft(
            account: "me@outlook.com",
            from: SendAs(email: "me@outlook.com", name: "Ian", isDefault: true),
            to: "a@example.com",
            subject: "Plain",
            body: "Hello there."
        )
        XCTAssertEqual(MicrosoftProvider.draftPayload(plainDraft).body?.contentType, "text")

        let mdDraft = Draft(
            account: "me@outlook.com",
            from: SendAs(email: "me@outlook.com", name: "Ian", isDefault: true),
            to: "a@example.com",
            subject: "Formatted",
            body: "Hello **world**."
        )
        let payload = MicrosoftProvider.draftPayload(mdDraft)
        XCTAssertEqual(payload.body?.contentType, "html")
        XCTAssertEqual(payload.body?.content.contains("<strong>world</strong>"), true)
    }

    // MARK: - Live editor spans & AppKit pre-rendering

    func testEditorSpansCoverExactUTF16RangesIncludingEmoji() {
        let text = "🎉 **bold** and *italic*"
        let spans = ComposeMarkdown.spans(in: text)
        let ns = text as NSString

        let boldSpans = spans.filter { $0.kind == .bold }
        XCTAssertEqual(boldSpans.map { ns.substring(with: $0.range) }, ["bold"])

        let italicSpans = spans.filter { $0.kind == .italic }
        XCTAssertEqual(italicSpans.map { ns.substring(with: $0.range) }, ["italic"])

        let syntaxSpans = spans.filter { $0.kind == .syntax }
        XCTAssertEqual(syntaxSpans.map { ns.substring(with: $0.range) }, ["**", "**", "*", "*"])
    }

    @MainActor
    func testGhostTextViewAppliesLiveBoldAndItalicTraits() throws {
        let view = GhostTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.isRichText = false
        view.string = "*Root cause* and **bold** and ***both***"
        view.applyMarkdownStyling()

        let storage = try XCTUnwrap(view.textStorage)
        let ns = view.string as NSString
        let fm = NSFontManager.shared

        let italicLoc = ns.range(of: "Root cause").location
        let italicFont = try XCTUnwrap(storage.attribute(.font, at: italicLoc, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(fm.traits(of: italicFont).contains(.italicFontMask))
        XCTAssertFalse(fm.traits(of: italicFont).contains(.boldFontMask))

        let boldLoc = ns.range(of: "bold").location
        let boldFont = try XCTUnwrap(storage.attribute(.font, at: boldLoc, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(fm.traits(of: boldFont).contains(.boldFontMask))
        XCTAssertFalse(fm.traits(of: boldFont).contains(.italicFontMask))

        let bothLoc = ns.range(of: "both").location
        let bothFont = try XCTUnwrap(storage.attribute(.font, at: bothLoc, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(fm.traits(of: bothFont).contains(.boldFontMask))
        XCTAssertTrue(fm.traits(of: bothFont).contains(.italicFontMask))

        // Syntax delimiter stays non-italic / dimmed
        let markerFont = try XCTUnwrap(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertFalse(fm.traits(of: markerFont).contains(.italicFontMask))
    }

    @MainActor
    func testToggleWrapWrapsAndUnwrapsSelection() {
        let view = GhostTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.string = "Root cause"
        view.setSelectedRange(NSRange(location: 0, length: 10))
        view.toggleWrap(delimiter: "**")
        XCTAssertEqual(view.string, "**Root cause**")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 2, length: 10))

        // Calling again unwraps cleanly.
        view.toggleWrap(delimiter: "**")
        XCTAssertEqual(view.string, "Root cause")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 10))
    }
}
