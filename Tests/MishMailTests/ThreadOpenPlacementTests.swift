import AppKit
import XCTest

@MainActor
final class ThreadOpenPlacementTests: XCTestCase {
    private func message(html: String?) -> Message {
        Message(id: "a:m1", accountId: "a", gmailId: "m1", threadId: "a:t",
                fromHeader: "", toHeader: "", ccHeader: "", bccHeader: "",
                subject: "", date: Date(), snippet: "",
                bodyText: "text", bodyHTML: html,
                messageIdHeader: "", referencesHeader: "",
                labelIds: "INBOX", isUnread: false, hasAttachment: false)
    }

    private func prep(textHead: String? = nil, bytes: Int = 10) -> MessageHTMLPrep {
        MessageHTMLPrep(textHead: textHead, htmlHead: nil, hasQuotedTrail: textHead != nil,
                        htmlBytes: bytes, htmlHeadBytes: 0, documents: nil)
    }

    private func place(_ message: Message?, _ prep: MessageHTMLPrep?, known: Bool = false) -> String? {
        HTMLBodyRenderPolicy.messageToPlace(newest: message, prep: prep) { _ in known }
    }

    func testWaitsOnlyForAnHTMLBodyWithoutAKnownHeight() {
        let html = message(html: "<p>Hi</p>")
        XCTAssertEqual(place(html, prep()), "a:m1")
        XCTAssertNil(place(html, prep(), known: true))
        XCTAssertNil(place(html, prep(textHead: "Hi")))
        XCTAssertNil(place(html, nil))
        XCTAssertNil(place(message(html: nil), prep()))
        XCTAssertNil(place(nil, prep()))
        // Shows a "load" button instead of a body.
        XCTAssertNil(place(html, prep(bytes: HTMLBodyRenderPolicy.maximumAutomaticBytes + 1)))
    }

    func testKnownHeightMatchesTheWholeMessageId() {
        var cache = HTMLBodyHeightCache()
        cache.store(200, width: 600, for: "a:m1:full|r=0|f=1.000")
        XCTAssertTrue(cache.hasHeight(messageId: "a:m1"))
        XCTAssertFalse(cache.hasHeight(messageId: "a:m"))
        XCTAssertFalse(cache.hasHeight(messageId: "a:m2"))
    }

    /// SwiftUI can restore its older offset after the content grew.
    func testHoldSurvivesAnOffsetWrittenBack() {
        final class Flipped: NSView { override var isFlipped: Bool { true } }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        let document = Flipped(frame: NSRect(x: 0, y: 0, width: 300, height: 2000))
        scroll.documentView = document
        let marker = ThreadScrollMarker.MarkerView(frame: NSRect(x: 0, y: 700, width: 300, height: 900))
        document.addSubview(marker)
        let hold = ThreadScrollHold()
        hold.register(marker, for: "m")

        hold.holdAtTop("m")
        XCTAssertEqual(scroll.contentView.bounds.minY, 700)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 44))
        XCTAssertEqual(scroll.contentView.bounds.minY, 700)

        hold.release()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 44))
        XCTAssertEqual(scroll.contentView.bounds.minY, 44)
    }
}
