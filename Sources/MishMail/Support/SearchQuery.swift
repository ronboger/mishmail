import Foundation

/// Parsed search query (Cmd-K and the search field). Supports Gmail-style
/// operators alongside free text:
///   from:alice  from:"Alice Smith"  from:me  to:bob  to:me  cc:bob  bcc:bob
///   subject:invoice  label:work  label:"Deal Flow"  label:deal-flow
///   category:updates  has:attachment  filename:pdf
///   is:unread  is:read  is:starred  is:important
///   after:2026/07/01  before:2026-07-31  older_than:1y  newer_than:2d
///   in:inbox  in:sent  in:drafts  in:snoozed  in:trash  in:spam  in:anywhere
///   -word  -"some words"  and a "-" before any operator above
/// Operators are case-insensitive; everything else is full-text search.
///
/// Gmail operators the local cache cannot answer (`larger:5M`, `has:drive`)
/// go to `unsupported`. As plain words they would hide every result.
struct SearchQuery: Equatable {
    /// Gmail-style mailbox scope. Default excludes trash + spam (gmail.com).
    enum Location: Equatable {
        /// All mail except trash and spam.
        case standard
        /// Trash only.
        case trash
        /// Spam only.
        case spam
        /// Include trash and spam.
        case anywhere
    }

    /// Mailboxes inside the scope. Trash and spam are here for `-in:trash`;
    /// `in:trash` itself sets `location`.
    enum Mailbox: Equatable {
        case inbox, sent, drafts, snoozed, trash, spam
    }

    /// One negated term. Every other filter has its own property.
    enum Exclusion: Equatable {
        case text(String)
        case from(String), to(String), cc(String), bcc(String)
        case subject(String), filename(String), label(String)
        case attachment, starred
        case mailbox(Mailbox)
    }

    var text = ""
    var from: String?
    var to: String?
    var cc: String?
    var bcc: String?
    var subject: String?
    var labels: [String] = []
    var filenames: [String] = []
    var hasAttachment = false
    /// nil = don't care, true = unread only, false = read only.
    var unread: Bool?
    var starred = false
    /// Inclusive lower bound (`after:` is that day's start-of-day).
    var after: Date?
    /// Exclusive upper bound (`before:` is that day's start-of-day).
    var before: Date?
    /// Mailbox scope (`in:trash` / `in:spam` / `in:anywhere`). Default is
    /// standard: hide trash and spam so a trash action removes the row from
    /// search results instead of bouncing back after reload.
    var location: Location = .standard
    /// `in:inbox`, `in:sent`, `in:drafts`, `in:snoozed`; all must hold.
    var mailboxes: [Mailbox] = []
    var exclusions: [Exclusion] = []
    /// Gmail operators, as typed, that only a Gmail search can apply.
    var unsupported: [String] = []

    /// True when the query is operators-only (no full-text part).
    var isFilterOnly: Bool {
        text.isEmpty && (hasFilters || location != .standard)
    }

    private var hasFilters: Bool {
        from != nil || to != nil || cc != nil || bcc != nil || subject != nil
            || !labels.isEmpty || !filenames.isEmpty || hasAttachment
            || unread != nil || starred || after != nil || before != nil
            || !mailboxes.isEmpty || !exclusions.isEmpty
    }

    /// Nothing but unsupported operators, so the local cache has no answer.
    /// Showing all mail under such a query would be wrong.
    var needsGmail: Bool {
        guard !unsupported.isEmpty, text.isEmpty, !hasFilters else { return false }
        return location == .standard || location == .anywhere
    }

    /// Whether a thread falls inside this query's mailbox scope (trash/spam).
    /// Shared by the SQL reload path and optimistic list updates so trash /
    /// spam from a search result stay hidden after the async reload.
    func includesLocation(inTrash: Bool, inSpam: Bool) -> Bool {
        switch location {
        case .standard: return !inTrash && !inSpam
        case .trash: return inTrash
        case .spam: return inSpam
        case .anywhere: return true
        }
    }

    /// Whether a thread is still in the query's `in:` mailboxes, so archive
    /// from an `in:inbox` search removes the row at once. Snoozed is not
    /// checked: Gmail's own snoozes have no local date.
    func includesMailboxes(inInbox: Bool, inSent: Bool, inDrafts: Bool) -> Bool {
        mailboxes.allSatisfy {
            switch $0 {
            case .inbox: return inInbox
            case .sent: return inSent
            case .drafts: return inDrafts
            case .snoozed, .trash, .spam: return true
            }
        }
    }

    static func parse(_ raw: String, now: Date = Date()) -> SearchQuery {
        var q = SearchQuery()
        var freeText: [String] = []
        for token in tokenize(raw) {
            if let term = negatedTerm(token) {
                if !q.apply(term, negated: true, now: now) {
                    q.exclusions.append(.text(unquote(term)))
                }
            } else if !q.apply(token, negated: false, now: now) {
                freeText.append(token)
            }
        }
        q.text = freeText.joined(separator: " ")
        return q
    }

    /// The term after a leading "-", or nil when the "-" is ordinary text
    /// (alone, "--", "->").
    private static func negatedTerm(_ token: String) -> String? {
        guard token.hasPrefix("-") else { return nil }
        let term = String(token.dropFirst())
        guard let first = term.first(where: { $0 != "\"" }),
              first.isLetter || first.isNumber,
              term.first == first || term.first == "\"" else { return nil }
        return term
    }

    /// Apply one `name:value` token. False when it is not an operator, or its
    /// value makes no sense for one: the caller keeps it as text.
    private mutating func apply(_ token: String, negated: Bool, now: Date) -> Bool {
        guard let colon = token.firstIndex(of: ":") else { return false }
        let name = token[..<colon].lowercased()
        let value = Self.unquote(String(token[token.index(after: colon)...]))
        let key = value.lowercased()

        /// "from: hello": an operator with no value is dropped.
        func person(_ field: WritableKeyPath<SearchQuery, String?>,
                    _ exclusion: (String) -> Exclusion) -> Bool {
            guard !value.isEmpty else { return true }
            if negated { exclusions.append(exclusion(value)) } else { self[keyPath: field] = value }
            return true
        }
        func label(_ name: String) {
            if negated { exclusions.append(.label(name)) } else { labels.append(name) }
        }

        switch name {
        case "from": return person(\.from, Exclusion.from)
        case "to": return person(\.to, Exclusion.to)
        case "cc": return person(\.cc, Exclusion.cc)
        case "bcc": return person(\.bcc, Exclusion.bcc)
        case "subject": return person(\.subject, Exclusion.subject)
        case "label":
            if !value.isEmpty { label(value) }
            return true
        case "filename":
            guard !value.isEmpty else { return true }
            if negated { exclusions.append(.filename(value)) } else { filenames.append(value) }
            return true
        case "category":
            guard let id = Self.categoryLabels[key] else { break }
            label(id)
            return true
        case "has" where key == "attachment":
            if negated { exclusions.append(.attachment) } else { hasAttachment = true }
            return true
        case "is", "in":
            if applyState(key, negated: negated) { return true }
        case "after", "newer", "before", "older":
            guard let day = Self.parseDate(value) else { return false }
            bound((name == "after" || name == "newer") != negated, day)
            return true
        case "newer_than", "older_than":
            guard let date = Self.parseAge(value, now: now) else { return false }
            bound((name == "newer_than") != negated, date)
            return true
        default: break
        }
        guard Self.isGmailOnly(name: name, value: key) else { return false }
        unsupported.append(negated ? "-" + token : token)
        return true
    }

    /// `is:` and `in:` values. Gmail accepts most of them after either name.
    private mutating func applyState(_ value: String, negated: Bool) -> Bool {
        func mailbox(_ box: Mailbox) {
            if negated { exclusions.append(.mailbox(box)) } else { mailboxes.append(box) }
        }
        switch value {
        case "unread": unread = !negated
        case "read": unread = negated
        case "starred":
            if negated { exclusions.append(.starred) } else { starred = true }
        case "important":
            if negated { exclusions.append(.label("IMPORTANT")) } else { labels.append("IMPORTANT") }
        case "inbox": mailbox(.inbox)
        case "sent": mailbox(.sent)
        case "draft", "drafts": mailbox(.drafts)
        case "snoozed": mailbox(.snoozed)
        case "trash":
            if negated { mailbox(.trash) } else { location = .trash }
        case "spam":
            if negated { mailbox(.spam) } else { location = .spam }
        case "anywhere" where !negated: location = .anywhere
        default: return false
        }
        return true
    }

    /// Several date terms must all hold, so the tightest bound wins.
    private mutating func bound(_ isLower: Bool, _ date: Date) {
        if isLower {
            after = max(after ?? date, date)
        } else {
            before = min(before ?? date, date)
        }
    }

    private static let categoryLabels = [
        "promotions": "CATEGORY_PROMOTIONS", "social": "CATEGORY_SOCIAL",
        "updates": "CATEGORY_UPDATES", "forums": "CATEGORY_FORUMS",
    ]

    /// Gmail operators with no local data behind them. Only values Gmail
    /// knows count, so "has:coffee" and "size: large" stay text.
    private static func isGmailOnly(name: String, value: String) -> Bool {
        guard !value.isEmpty else { return false }
        switch name {
        case "larger", "smaller", "size":
            return value.range(of: #"^\d+(k|kb|m|mb|g|gb)?$"#, options: .regularExpression) != nil
        case "list", "deliveredto", "rfc822msgid":
            return true
        case "category":
            return ["primary", "reservations", "purchases"].contains(value)
        case "has":
            return ["drive", "document", "spreadsheet", "presentation", "youtube",
                    "userlabels", "nouserlabels"].contains(value)
                || ["-star", "-bang", "-guillemet", "-check", "-info", "-question"]
                    .contains(where: value.hasSuffix)
        case "is", "in":
            return ["muted", "chat", "chats", "archive"].contains(value)
        default:
            return false
        }
    }

    /// Split on whitespace, keeping quoted spans (`from:"John Doe"`) together.
    static func tokenize(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func unquote(_ s: String) -> String {
        var v = s
        if v.hasPrefix("\"") { v.removeFirst() }
        if v.hasSuffix("\"") { v.removeLast() }
        return v.trimmingCharacters(in: .whitespaces)
    }

    /// Parses a Gmail age (`12h`, `2d`, `3w`, `6m`, `1y`) into the date that long
    /// before `now`. `m` is months. Nil on anything else.
    static func parseAge(_ s: String, now: Date) -> Date? {
        guard let unit = s.last, let n = Int(s.dropLast()), (1...9999).contains(n) else { return nil }
        let component: Calendar.Component
        switch unit {
        case "h", "H": component = .hour
        case "d", "D": component = .day
        case "w", "W": component = .weekOfYear
        case "m", "M": component = .month
        case "y", "Y": component = .year
        default: return nil
        }
        return Calendar.current.date(byAdding: component, value: -n, to: now)
    }

    /// Parses `YYYY/MM/DD` or `YYYY-MM-DD` (Gmail-style) into that day's
    /// start-of-day in the local calendar. Returns nil on anything else, so a
    /// bad date leaves the token as free text.
    static func parseDate(_ s: String) -> Date? {
        let parts = s.split(whereSeparator: { $0 == "/" || $0 == "-" })
        guard parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d), y >= 1970 else { return nil }
        var comps = DateComponents()
        comps.year = y; comps.month = m; comps.day = d
        guard let date = Calendar.current.date(from: comps) else { return nil }
        // Calendar.date(from:) rolls impossible days over (Feb 30 → Mar 2)
        // rather than failing, so reject anything that didn't round-trip.
        let check = Calendar.current.dateComponents([.year, .month, .day], from: date)
        guard check.year == y, check.month == m, check.day == d else { return nil }
        return Calendar.current.startOfDay(for: date)
    }
}
