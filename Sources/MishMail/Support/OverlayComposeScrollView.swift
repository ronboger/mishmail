import AppKit

/// NSScrollView that never yields to legacy scrollers.
///
/// AppKit resets `scrollerStyle` when `NSScroller.preferredScrollerStyle`
/// changes (mouse connect, System Settings). Legacy style steals ~15pt of
/// clip width the moment the body overflows — the Enter-key reflow jump.
/// Forcing overlay here (not just in makeNSView) closes the one-frame window
/// where a style flip could still reflow before the next updateNSView.
///
/// The scroller exists only while the user scrolls. An edit makes the text
/// taller than the editor until SwiftUI resizes it one runloop turn later, and
/// in a height-capped editor each new line scrolls to the caret. AppKit
/// reveals the overlay scroller for both, so it popped up on every Return.
final class OverlayComposeScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    override func scrollWheel(with event: NSEvent) {
        if !hasVerticalScroller { hasVerticalScroller = true }
        super.scrollWheel(with: event)
    }

    /// Call on every edit.
    func hideScrollerForTyping() {
        if hasVerticalScroller { hasVerticalScroller = false }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        super.scrollerStyle = .overlay
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        super.scrollerStyle = .overlay
    }
}
