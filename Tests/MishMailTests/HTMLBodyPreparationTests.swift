import XCTest

@MainActor
final class HTMLBodyPreparationTests: XCTestCase {
    private let html = """
    <div>New reply body</div>
    <div class="gmail_quote">On Mon, someone wrote:<br>history</div>
    """

    private func message(html: String?) -> Message {
        Message(id: "a:m1", accountId: "a", gmailId: "m1", threadId: "a:t",
                fromHeader: "", toHeader: "", ccHeader: "", bccHeader: "",
                subject: "", date: Date(), snippet: "",
                bodyText: "text", bodyHTML: html,
                messageIdHeader: "", referencesHeader: "",
                labelIds: "INBOX", isUnread: false, hasAttachment: false)
    }

    private func request(_ html: String?, images: Bool = false,
                         inlined: String? = nil) -> HTMLBodyRequest? {
        func prep(_ html: String?) -> MessageHTMLPrep {
            MessageHTMLPrepBuilder.prep(bodyText: "text", bodyHTML: html, fontScale: 1)
        }
        return .opening(message(html: html), prep: prep(html),
                        inlinedHTML: inlined, inlinedPrep: inlined.map(prep),
                        allowRemoteImages: images, fontScale: 1)
    }

    func testRequestsTheVariantTheCardOpensWith() {
        let authored = request(html)
        XCTAssertEqual(authored?.key.contentID, "a:m1:authored")
        XCTAssertEqual(authored?.html.contains("New reply body"), true)
        XCTAssertEqual(authored?.html.contains("gmail_quote"), false)
        XCTAssertNotNil(authored?.preassembled)

        XCTAssertEqual(request("<p>Hello</p>")?.key.contentID, "a:m1:full")
        XCTAssertEqual(request("<p>Hello</p>", inlined: "<p>Inlined</p>")?.key.contentID,
                       "a:m1:full:cid")
    }

    func testNothingToPrepare() {
        XCTAssertNil(request(nil))
        XCTAssertNil(request(html, images: true))
        let huge = String(repeating: "x", count: HTMLBodyRenderPolicy.maximumAutomaticBytes + 1)
        XCTAssertNil(request("<div>\(huge)</div>"))
    }

    func testLimitEndsASlowPreparation() async {
        let started = Date()
        await HTMLBodyPreparationLimit.run(50_000_000) {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)

        var ran = false
        await HTMLBodyPreparationLimit.run { ran = true }
        XCTAssertTrue(ran)
    }
}
