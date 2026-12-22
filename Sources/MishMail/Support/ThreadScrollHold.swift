import AppKit
import SwiftUI

/// Keeps one message card at a fixed place on screen while the conversation
/// around it changes height.
///
/// SwiftUI's `ScrollView` keeps the raw content offset when content above the
/// viewport grows or shrinks. In a thread that reads as a jump: opening a lower
/// message closes the long one above it, and the unchanged offset lands deep
/// inside the message just opened. A hold records where the card's top edge is
/// before the change and corrects the clip view inside the same layout pass,
/// so no intermediate frame is drawn.
///
/// A hold ends on the first user scroll or key press, on any programmatic
/// scroll (callers `release()`), or after `duration`.
@MainActor
final class ThreadScrollHold {
    struct Position: Equatable {
        let messageId: String
        /// Card top relative to the viewport top; negative when scrolled past.
        let offsetY: CGFloat
    }

    /// Long enough for a freshly mounted HTML body to report its height.
    private static let duration: TimeInterval = 1.5

    private struct WeakMarker { weak var view: NSView? }
    private var markers: [String: WeakMarker] = [:]
    private var held: Position?
    private var observers: [NSObjectProtocol] = []
    private var eventMonitor: Any?
    private var expiry: DispatchWorkItem?

    var isHolding: Bool { held != nil }

    func register(_ view: NSView, for id: String) {
        if markers[id]?.view !== view { markers[id] = WeakMarker(view: view) }
    }

    /// Where `id` sits right now, or nil while it is not mounted in a scroll view.
    func position(of id: String) -> Position? {
        guard let geometry = geometry(of: id) else { return nil }
        return Position(messageId: id, offsetY: geometry.minY)
    }

    /// The first card that is at least partly on screen.
    func topVisiblePosition() -> Position? {
        var top: Position?
        for id in markers.keys {
            guard let card = geometry(of: id),
                  card.maxY > card.coveredTop + 1, card.minY < card.viewportHeight else { continue }
            if let current = top, current.offsetY <= card.minY { continue }
            top = Position(messageId: id, offsetY: card.minY)
        }
        return top
    }

    /// Hold the card the user clicked. Call before the state change that moves
    /// it. A header partly under the toolbar comes out just below it: the
    /// scroll range is only sure to reach that far while the body loads.
    func hold(_ id: String) {
        guard let card = geometry(of: id) else { return release() }
        hold(at: Position(messageId: id, offsetY: max(card.minY, card.coveredTop)))
    }

    /// Bring the card to the top of the viewport, or as near as the content
    /// allows, and keep doing so while its body loads.
    func holdAtTop(_ id: String) {
        guard let card = geometry(of: id) else { return release() }
        hold(at: Position(messageId: id, offsetY: card.coveredTop))
    }

    func holdTopVisible() {
        guard let position = topVisiblePosition() else { return release() }
        hold(at: position)
    }

    /// Move the card to `position` and keep it there. False when the card is
    /// not mounted any more.
    @discardableResult
    func hold(at position: Position) -> Bool {
        release()
        guard let marker = markers[position.messageId]?.view,
              let scrollView = marker.enclosingScrollView,
              let document = scrollView.documentView else { return false }
        held = position

        // The card can move because any container between it and the document
        // moved, so watch the whole chain.
        var view: NSView? = marker
        while let current = view {
            observeFrame(of: current)
            if current === document { break }
            view = current.superview
        }
        // SwiftUI can write its own older offset back after it resizes the
        // document, with no frame change left to correct it.
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.correct() }
            })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.release() }
            })
        // Mice without scroll phases never post a live scroll.
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .keyDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.release() }
                return event
            }
        let expiry = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.release() }
        }
        self.expiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.duration, execute: expiry)
        correct()
        return true
    }

    func release() {
        held = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        expiry?.cancel()
        expiry = nil
    }

    private func observeFrame(of view: NSView) {
        view.postsFrameChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: view, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.correct() }
            })
    }

    private func correct() {
        guard let held,
              let current = geometry(of: held.messageId),
              abs(current.minY - held.offsetY) > 0.5,
              let scrollView = markers[held.messageId]?.view?.enclosingScrollView
        else { return }
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin.y += current.minY - held.offsetY
        let target = clip.constrainBoundsRect(bounds).origin
        guard abs(target.y - clip.bounds.origin.y) > 0.5 else { return }
        clip.scroll(to: target)
        scrollView.reflectScrolledClipView(clip)
    }

    private struct Geometry {
        let minY: CGFloat
        let maxY: CGFloat
        /// Height the toolbar covers: the scroll view runs underneath it.
        let coveredTop: CGFloat
        let viewportHeight: CGFloat
    }

    private func geometry(of id: String) -> Geometry? {
        guard let marker = markers[id]?.view,
              let scrollView = marker.enclosingScrollView,
              let document = scrollView.documentView else { return nil }
        let frame = marker.convert(marker.bounds, to: document)
        let clip = scrollView.contentView.bounds
        return Geometry(minY: frame.minY - clip.minY,
                        maxY: frame.maxY - clip.minY,
                        coveredTop: scrollView.contentInsets.top,
                        viewportHeight: clip.height)
    }
}

/// Invisible view behind a message card that tells `ThreadScrollHold` where
/// the card is.
struct ThreadScrollMarker: NSViewRepresentable {
    let messageId: String
    let hold: ThreadScrollHold

    final class MarkerView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        hold.register(view, for: messageId)
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {
        hold.register(view, for: messageId)
    }
}

extension VerticalAlignment {
    private enum ReadingTop: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { 0 }
    }
    private enum NoReadingTop: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { 0 }
    }
    /// Top edge of the open message, read by `ReadingReserveLayout`.
    static let readingTop = VerticalAlignment(ReadingTop.self)
    /// Set by every other card. Switching the guide instead of the modifier
    /// keeps the card's identity; a branch would remount its web view.
    static let noReadingTop = VerticalAlignment(NoReadingTop.self)
}

/// Adds just enough space at the end of the conversation for the open message
/// to reach the top of the viewport. The space belongs to the conversation, not
/// to the last card, so a new message or a draft below the open one does not
/// take it away and pull the scroll position with it.
struct ReadingReserveLayout: Layout {
    let viewportHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews,
                      cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let dimensions = content.dimensions(
            in: ProposedViewSize(width: proposal.width, height: nil))
        var height = dimensions.height
        if let top = dimensions[explicit: .readingTop] {
            height = max(height, top + viewportHeight)
        }
        return CGSize(width: dimensions.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin, anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
