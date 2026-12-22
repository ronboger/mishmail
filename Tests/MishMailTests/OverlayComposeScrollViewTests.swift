import AppKit
import XCTest

@MainActor
final class OverlayComposeScrollViewTests: XCTestCase {
    private func wheel(_ dy: Int32) throws -> NSEvent {
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                       wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0))
        return try XCTUnwrap(NSEvent(cgEvent: cg))
    }

    func testScrollerOnlyExistsWhileTheUserScrolls() throws {
        let scroll = OverlayComposeScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        scroll.documentView = text
        text.string = String(repeating: "line\n", count: 40)
        XCTAssertFalse(scroll.hasVerticalScroller)

        let width = scroll.contentView.bounds.width
        scroll.scrollWheel(with: try wheel(-20))
        XCTAssertTrue(scroll.hasVerticalScroller)
        // Overlay style: showing it never rewraps the text.
        XCTAssertEqual(scroll.contentView.bounds.width, width)

        scroll.hideScrollerForTyping()
        XCTAssertFalse(scroll.hasVerticalScroller)
    }
}
