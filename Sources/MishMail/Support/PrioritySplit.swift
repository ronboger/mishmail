import Foundation

/// Splits the Inbox into two pinned sections, Starred and VIP, and everything
/// else, preserving the incoming (date-sorted) order. What pins is a user
/// choice: VIP senders only, starred only (a tight, hand-picked section), or
/// starred plus Gmail's IMPORTANT label (Gmail's own priority prediction —
/// broader). No local AI either way.
enum PrioritySplit {
    enum Mode: String, CaseIterable {
        case off
        case vips
        case starred
        case starredImportant

        var title: String {
            switch self {
            case .off: return "Off — chronological"
            case .vips: return "VIPs only"
            case .starred: return "Starred"
            case .starredImportant: return "Starred + Important"
            }
        }
    }

    /// Cutoff for the Priority recency window. `days <= 0` means no window
    /// (all starred / IMPORTANT qualify by mode alone).
    static func cutoff(days: Int, now: Date = Date()) -> Date? {
        guard days > 0 else { return nil }
        return now.addingTimeInterval(-TimeInterval(days) * 86_400)
    }

    /// Normalize a stored max-count setting: `nil` or `<= 0` means no cap.
    static func cap(_ raw: Int) -> Int? {
        raw > 0 ? raw : nil
    }

    /// The user's choices, as Settings stores them. An absent key means the
    /// same default as the `@AppStorage` declarations.
    struct Settings: Equatable {
        var mode: Mode = .starred
        var vipAlwaysPins = true
        /// 0 = no recency window.
        var windowDays = 7
        /// 0 = no limit.
        var maxCount = 10
        /// 0 = no limit.
        var vipMaxCount = 5

        var showsVIPs: Bool { mode == .vips || (mode != .off && vipAlwaysPins) }
        var newerThan: Date? { PrioritySplit.cutoff(days: windowDays) }

        static func stored(in defaults: UserDefaults = .standard) -> Settings {
            var s = Settings()
            s.mode = defaults.string(forKey: "priorityMode").flatMap(Mode.init) ?? s.mode
            s.vipAlwaysPins = defaults.object(forKey: "vipAlwaysPins") as? Bool ?? s.vipAlwaysPins
            s.windowDays = defaults.object(forKey: "priorityWindowDays") as? Int ?? s.windowDays
            s.maxCount = defaults.object(forKey: "priorityMaxCount") as? Int ?? s.maxCount
            s.vipMaxCount = defaults.object(forKey: "vipMaxCount") as? Int ?? s.vipMaxCount
            return s
        }
    }

    /// Whether a thread belongs in the Starred section, before its limit.
    /// Who sent it does not matter here: VIP mail has a section of its own.
    ///
    /// - Parameter hiddenCategories: effective category-hide set (CATEGORY_* ids).
    ///   Manually starred threads always pin regardless of this set. Only the
    ///   IMPORTANT-only pin (`.starredImportant` mode, not starred) is
    ///   suppressed when the thread sits in a hidden category.
    /// - Parameter newerThan: when non-nil, also requires
    ///   `thread.lastDate >= newerThan`.
    static func pinsAsStarred(_ thread: MailThread, mode: Mode,
                              hiddenCategories: Set<String> = [],
                              newerThan: Date? = nil) -> Bool {
        switch mode {
        case .off, .vips:
            return false
        case .starred:
            return thread.isStarred && isWithinWindow(thread, newerThan: newerThan)
        case .starredImportant:
            guard isWithinWindow(thread, newerThan: newerThan) else { return false }
            if thread.isStarred { return true }
            return thread.labels.contains("IMPORTANT")
                && !isInHiddenCategory(thread, hide: hiddenCategories)
        }
    }

    struct Sections {
        var starred: [MailThread] = []
        var vip: [MailThread] = []
        /// VIP threads over the limit. They are also in `rest`, at their date.
        var vipOverflow = 0
        var rest: [MailThread] = []
    }

    /// Each thread lands in exactly one section. A starred thread from a VIP is
    /// Starred; it is VIP only when the Starred section does not take it (over
    /// the limit, or outside the recency window). The recency window and hidden
    /// categories do not apply to VIPs — VIPs are people.
    static func sections(_ threads: [MailThread], settings: Settings,
                         vipThreadIds: Set<String> = [],
                         hiddenCategories: Set<String> = [],
                         newerThan: Date? = nil) -> Sections {
        guard settings.mode != .off else { return Sections(rest: threads) }
        let starLimit = cap(settings.maxCount) ?? .max
        let vipLimit = cap(settings.vipMaxCount) ?? .max
        var out = Sections()
        for thread in threads {
            if out.starred.count < starLimit,
               pinsAsStarred(thread, mode: settings.mode,
                             hiddenCategories: hiddenCategories, newerThan: newerThan) {
                out.starred.append(thread)
            } else if settings.showsVIPs, vipThreadIds.contains(thread.id) {
                if out.vip.count < vipLimit {
                    out.vip.append(thread)
                } else {
                    out.vipOverflow += 1
                    out.rest.append(thread)
                }
            } else {
                out.rest.append(thread)
            }
        }
        return out
    }

    /// `nil` window means no recency filter.
    private static func isWithinWindow(_ thread: MailThread, newerThan: Date?) -> Bool {
        guard let newerThan else { return true }
        return thread.lastDate >= newerThan
    }

    /// Membership matches `StarStickiness.isInHiddenCategory` / SQL CategoryHide.
    private static func isInHiddenCategory(_ thread: MailThread, hide: Set<String>) -> Bool {
        StarStickiness.isInHiddenCategory(
            hide: hide,
            inPromotions: thread.inPromotions,
            inSocial: thread.inSocial,
            labelIds: thread.labelIds)
    }

    /// Pulls every plausible email address out of free-form text — comma or
    /// newline separated lists, "Name <email>" forms, pasted CSV columns.
    /// Lowercased, deduped, original order preserved.
    static func parseEmails(_ text: String) -> [String] {
        let pattern = #"[A-Z0-9a-z._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        var out: [String] = []
        for match in regex.matches(in: text, range: range) {
            guard let r = Range(match.range, in: text) else { continue }
            let email = text[r].lowercased()
            if seen.insert(email).inserted { out.append(email) }
        }
        return out
    }
}
