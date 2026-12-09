import Foundation

/// How many message cards may keep a live body open at once.
///
/// The normal reading pane is single-active so HTML-heavy threads do not
/// accumulate WKWebViews. Side-by-side compose allows opening additional reference
/// messages without closing the current one.
enum MessageExpandPolicy: Equatable {
    /// At most one sent card expanded (default reading pane).
    case single
    /// Any number of cards expanded (side-by-side compose).
    case multiple

    /// Toggle `id` open/closed under this policy.
    func applyingToggle(id: String, currently: Set<String>) -> Set<String> {
        let isOpen = currently.contains(id)
        switch self {
        case .single:
            return isOpen ? [] : [id]
        case .multiple:
            var next = currently
            if isOpen { next.remove(id) } else { next.insert(id) }
            return next
        }
    }

    /// Force-open `id` without collapsing siblings when multiple is allowed.
    func applyingExpand(id: String, currently: Set<String>) -> Set<String> {
        switch self {
        case .single:
            return [id]
        case .multiple:
            var next = currently
            next.insert(id)
            return next
        }
    }

    /// Opening either presentation hydrates only the latest sent message.
    static func initialExpandedIds(lastNonDraftId: String?) -> Set<String> {
        lastNonDraftId.map { [$0] } ?? []
    }
}
