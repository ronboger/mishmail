import AppKit
import WebKit

/// Paints a message body out of sight before the reading pane needs it.
///
/// A body that opens cold is drawn in steps: an empty card, a card at a
/// guessed height, then the text at its real height. Everything below it moves
/// each time. The pane keeps what it shows until the next body is painted at
/// its final size, then changes once.
@MainActor
enum HTMLBodyPreparation {
    /// Width of the bodies in the reading pane; 0 before the first one.
    private(set) static var bodyWidth: CGFloat = 0
    private static weak var window: NSWindow?
    private static weak var stage: NSView?

    static func noteBody(width: CGFloat, in window: NSWindow?) {
        guard width > 0, let window else { return }
        bodyWidth = width
        self.window = window
    }

    static func isReady(_ request: HTMLBodyRequest?) -> Bool {
        guard let request, bodyWidth > 0 else { return true }
        return HTMLWebViewPool.hasPrerendered(for: request.key)
            && HTMLBodyHeightCacheStore.height(for: request.key, width: bodyWidth) != nil
    }

    static func prepare(_ request: HTMLBodyRequest?) async {
        guard let request, !isReady(request) else { return }
        await HTMLBodyNeighborPrerender.paintAndPark(request) { !Task.isCancelled }
    }

    /// WebKit only paints a view that is in a visible window, so prepared
    /// views wait in the reading window, fully transparent.
    static func host(_ webView: NSView) {
        guard let content = window?.contentView else { return }
        let stage: NSView
        if let existing = Self.stage, existing.superview === content {
            stage = existing
        } else {
            Self.stage?.removeFromSuperview()
            stage = StageView(frame: .zero)
            content.addSubview(stage, positioned: .below, relativeTo: nil)
            Self.stage = stage
        }
        webView.autoresizingMask = []
        stage.addSubview(webView)
    }

    private final class StageView: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            alphaValue = 0
            setAccessibilityHidden(true)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
