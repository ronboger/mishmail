import Foundation
import GRDB

/// Thread query for a committed search (the search branch of
/// `MailStore.reloadThreads`).
///
/// Extracted from `MailStore` so hostless unit tests run the production SQL
/// against an in-memory database — same pattern as `SearchFTS` and
/// `ThreadListQuery`. `MailStore` only snapshots its MainActor state into a
/// `Context` and calls `fetch`.
enum SearchThreadQuery {
    /// MainActor state the query needs, captured before the pool read.
    struct Context {
        /// Every known label (all accounts) for `label:` name resolution.
        var labels: [LabelRow] = []
        /// Threads just marked read/unread: they stay listed under
        /// `is:unread` / `is:read` (same as filter chips).
        var keepIds: [String] = []
        /// Just-unstarred threads: they stay under `is:starred` until the
        /// search is cleared (read-state keepIds parity).
        var starKeepIds: [String] = []
        /// Sidebar account focus; nil searches every account.
        var accountId: String?
        /// Send-as addresses per account, for `from:me` / `to:me`. The
        /// account's own address needs no entry.
        var ownAliases: [String: [String]] = [:]
        /// Threads Gmail returned for this same query (`ServerSearchMatches`).
        var gmailMatchIds: [String] = []
    }

    /// Threads matching `search`, without ORDER BY / LIMIT.
    static func request(search: String, db: Database,
                        context: Context) throws -> QueryInterfaceRequest<MailThread> {
        let parsed = SearchQuery.parse(search)
        // Only operators the cache cannot answer: all mail is not a result.
        if parsed.needsGmail { return MailThread.none() }
        var q = MailThread.all()
        if !parsed.text.isEmpty {
            q = try SearchFTS.filter(q, db: db, text: parsed.text)
        }
        func add(_ condition: Condition, negated: Bool = false) {
            q = q.filter(sql: negated ? "NOT \(condition.sql)" : condition.sql,
                         arguments: condition.arguments)
        }
        if let from = parsed.from { add(sender(from, context)) }
        if let to = parsed.to { add(recipient(to, recipientHeaders, context)) }
        if let cc = parsed.cc { add(recipient(cc, ["ccHeader"], context)) }
        if let bcc = parsed.bcc { add(recipient(bcc, ["bccHeader"], context)) }
        if let subject = parsed.subject { add(contains("subject", subject)) }
        for name in parsed.filenames { add(filename(name)) }
        if let unread = parsed.unread {
            q = q.filter(Column("isUnread") == unread
                         || context.keepIds.contains(Column("id")))
        }
        if parsed.starred {
            q = q.filter(Column("isStarred") == true
                         || context.starKeepIds.contains(Column("id")))
        }
        if let after = parsed.after {
            q = q.filter(Column("lastDate") >= after)
        }
        if let before = parsed.before {
            q = q.filter(Column("lastDate") < before)
        }
        for name in parsed.labels {
            add(label(name, context, starKeepIds: context.starKeepIds))
        }
        if parsed.hasAttachment { q = q.filter(Column("hasAttachment") == true) }
        for box in parsed.mailboxes { add(mailbox(box)) }
        for exclusion in parsed.exclusions {
            switch exclusion {
            case .text(let words):
                // The whole word or phrase, not a prefix: "-art" must not
                // hide "article". Nothing to match means nothing to hide.
                guard let pattern = FTS5Pattern(matchingPhrase: words) else { continue }
                add(("(thread.id IN (\(SearchFTS.matchingThreadIdsSQL)))", [pattern]),
                    negated: true)
            case .from(let who): add(sender(who, context), negated: true)
            case .to(let who): add(recipient(who, recipientHeaders, context), negated: true)
            case .cc(let who): add(recipient(who, ["ccHeader"], context), negated: true)
            case .bcc(let who): add(recipient(who, ["bccHeader"], context), negated: true)
            case .subject(let words): add(contains("subject", words), negated: true)
            case .filename(let name): add(filename(name), negated: true)
            case .label(let name): add(label(name, context), negated: true)
            case .attachment: q = q.filter(Column("hasAttachment") == false)
            case .starred: q = q.filter(Column("isStarred") == false)
            case .mailbox(let box): add(mailbox(box), negated: true)
            }
        }
        // Gmail search excludes trash/spam unless in:trash / in:spam /
        // in:anywhere. Without this, optimistic trash removes the row
        // and the async reload immediately brings it back.
        switch parsed.location {
        case .standard:
            q = q.filter(Column("inTrash") == false && Column("inSpam") == false)
        case .trash:
            q = q.filter(Column("inTrash") == true)
        case .spam:
            q = q.filter(Column("inSpam") == true)
        case .anywhere:
            break
        }
        if let accountId = context.accountId {
            q = q.filter(Column("accountId") == accountId)
        }
        return q
    }

    // MARK: - Conditions

    /// One operator as SQL. The SQL is a single parenthesized or EXISTS term
    /// and never NULL, so NOT in front of it is the negated operator.
    private typealias Condition = (sql: String, arguments: StatementArguments)

    /// `to:` covers every recipient header, as Gmail does.
    private static let recipientHeaders = ["toHeader", "ccHeader", "bccHeader"]

    /// "%value%" with LIKE's own wildcards escaped: `_` is common in
    /// addresses and file names.
    private static func pattern(_ value: String) -> String {
        var escaped = ""
        for ch in value {
            if ch == "%" || ch == "_" || ch == "\\" { escaped.append("\\") }
            escaped.append(ch)
        }
        return "%\(escaped)%"
    }

    private static func contains(_ column: String, _ value: String) -> Condition {
        ("(\(column) LIKE ? ESCAPE '\\')", [pattern(value)])
    }

    private static func sender(_ who: String, _ context: Context) -> Condition {
        if isMe(who) { return ownAddress(in: ["fromHeader"], context) }
        // fromDisplay/participants hold display names, so an email
        // query ("from:x@y.com") must also check the raw header.
        // Prefer denorm fromEmail when present; still check headers
        // for threads not yet backfilled.
        let p = pattern(who)
        return ("""
            (fromDisplay LIKE ? ESCAPE '\\' OR participants LIKE ? ESCAPE '\\'
             OR fromEmail LIKE ? ESCAPE '\\'
             OR EXISTS (SELECT 1 FROM message
                        WHERE message.threadId = thread.id
                          AND message.fromHeader LIKE ? ESCAPE '\\'))
            """, [p, p, p, p])
    }

    /// Recipient headers live on messages, so match via EXISTS.
    private static func recipient(_ who: String, _ headers: [String],
                                  _ context: Context) -> Condition {
        if isMe(who) { return ownAddress(in: headers, context) }
        let ors = headers.map { "message.\($0) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ")
        return ("""
            EXISTS (SELECT 1 FROM message
                    WHERE message.threadId = thread.id AND (\(ors)))
            """, StatementArguments(headers.map { _ in pattern(who) }))
    }

    private static func isMe(_ who: String) -> Bool {
        who.caseInsensitiveCompare("me") == .orderedSame
    }

    /// `from:me` / `to:me`: the address of the account that holds the
    /// message, or one of its send-as aliases. Whole addresses only, so
    /// "ron@x.com" does not match "aaron@x.com".
    private static func ownAddress(in headers: [String], _ context: Context) -> Condition {
        var ors: [String] = []
        var args: [String] = []
        for header in headers {
            let addresses = """
                ' ' || lower(replace(replace(replace(message.\(header), \
                '<', ' '), '>', ' '), ',', ' ')) || ' '
                """
            ors.append("instr(\(addresses), ' ' || lower(message.accountId) || ' ') > 0")
            for (accountId, aliases) in context.ownAliases.sorted(by: { $0.key < $1.key }) {
                for alias in aliases where alias.caseInsensitiveCompare(accountId) != .orderedSame {
                    ors.append("(message.accountId = ? AND instr(\(addresses), ' ' || ? || ' ') > 0)")
                    args += [accountId, alias.lowercased()]
                }
            }
        }
        return ("""
            EXISTS (SELECT 1 FROM message
                    WHERE message.threadId = thread.id
                      AND (\(ors.joined(separator: " OR "))))
            """, StatementArguments(args))
    }

    private static func filename(_ name: String) -> Condition {
        ("""
            EXISTS (SELECT 1 FROM message
                    JOIN attachment ON attachment.messageId = message.id
                    WHERE message.threadId = thread.id
                      AND attachment.filename LIKE ? ESCAPE '\\')
            """, [pattern(name)])
    }

    private static func mailbox(_ box: SearchQuery.Mailbox) -> Condition {
        switch box {
        case .inbox: return ("(inInbox = 1)", [])
        case .sent: return ("(inSent = 1)", [])
        case .drafts: return ("(inDrafts = 1)", [])
        case .trash: return ("(inTrash = 1)", [])
        case .spam: return ("(inSpam = 1)", [])
        case .snoozed:
            return ("(snoozeUntil IS NOT NULL AND snoozeUntil > ?)", [Date()])
        }
    }

    /// A label name resolves to (account, label id) pairs: it can exist on
    /// several accounts, and an id means nothing outside its own. Unknown
    /// names fall back to the raw token uppercased, which covers system
    /// labels (STARRED…).
    private static func label(_ name: String, _ context: Context,
                              starKeepIds: [String] = []) -> Condition {
        let labels = AccountLabel.named(name, in: context.labels)
        if !labels.isEmpty { return AccountLabel.condition(anyOf: labels) }
        return systemLabel(name.uppercased(), starKeepIds: starKeepIds)
    }

    /// The denormalized flag when there is one: it is ahead of `labelIds`
    /// during an optimistic edit.
    private static func systemLabel(_ id: String, starKeepIds: [String]) -> Condition {
        switch id {
        case "STARRED":
            guard !starKeepIds.isEmpty else { return ("(isStarred = 1)", []) }
            let placeholders = starKeepIds.map { _ in "?" }.joined(separator: ",")
            return ("(isStarred = 1 OR id IN (\(placeholders)))", StatementArguments(starKeepIds))
        case "UNREAD": return ("(isUnread = 1)", [])
        case "INBOX": return ("(inInbox = 1)", [])
        case "TRASH": return ("(inTrash = 1)", [])
        case "SENT": return ("(inSent = 1)", [])
        case "DRAFT", "DRAFTS": return ("(inDrafts = 1)", [])
        case "SPAM": return ("(inSpam = 1)", [])
        case "CATEGORY_PROMOTIONS": return ("(inPromotions = 1)", [])
        case "CATEGORY_SOCIAL": return ("(inSocial = 1)", [])
        default:
            return ("(instr(' ' || labelIds || ' ', ' ' || ? || ' ') > 0)", [id])
        }
    }

    /// One window of results. Search always ranks by newest message
    /// (`lastDate`), with `id` as the tie-break.
    ///
    /// Gmail's matches come from a second read by primary key. Folded into
    /// the first as `… OR id IN (…)` they would cost it its indexes.
    static func fetch(search: String, db: Database, context: Context,
                      limit: Int) throws -> [MailThread] {
        let gmail = try gmailMatches(search: search, db: db, context: context)
        // Gmail applied the operators the local filter must ignore, so its
        // answer replaces the local one.
        if !context.gmailMatchIds.isEmpty,
           !SearchQuery.parse(search).unsupported.isEmpty {
            return Array(gmail.sorted(by: newestFirst).prefix(limit))
        }
        let local = try request(search: search, db: db, context: context)
            .order(Column("lastDate").desc, Column("id").desc)
            .limit(limit).fetchAll(db)
        return merge(local: local, gmail: gmail, limit: limit)
    }

    // MARK: - Gmail's matches

    /// Bound ids per statement, well under SQLite's variable limit.
    private static let idChunk = 500

    /// The threads behind `gmailMatchIds` that still belong in this list.
    /// Words, people, dates and labels are Gmail's decision. Account scope,
    /// trash/spam and the state a triage action changes are checked here, so
    /// a thread the user trashes or archives does not come back.
    private static func gmailMatches(search: String, db: Database,
                                     context: Context) throws -> [MailThread] {
        guard !context.gmailMatchIds.isEmpty else { return [] }
        let parsed = SearchQuery.parse(search)
        let keepIds = Set(context.keepIds), starKeepIds = Set(context.starKeepIds)
        let ids = context.gmailMatchIds
        var rows: [MailThread] = []
        for start in stride(from: 0, to: ids.count, by: idChunk) {
            let chunk = Array(ids[start..<min(start + idChunk, ids.count)])
            rows += try MailThread.filter(chunk.contains(Column("id"))).fetchAll(db)
        }
        return rows.filter { t in
            if let accountId = context.accountId, t.accountId != accountId { return false }
            if let unread = parsed.unread, t.isUnread != unread, !keepIds.contains(t.id) {
                return false
            }
            if parsed.starred, !t.isStarred, !starKeepIds.contains(t.id) { return false }
            return parsed.includesLocation(inTrash: t.inTrash, inSpam: t.inSpam)
                && parsed.includesMailboxes(
                    inInbox: t.inInbox, inSent: t.inSent, inDrafts: t.inDrafts)
        }
    }

    /// Both lists as one, newest first, without duplicates. Gmail's matches
    /// are often older than a full window of local ones, so they take their
    /// places first and the oldest local rows give way.
    static func merge(local: [MailThread], gmail: [MailThread], limit: Int) -> [MailThread] {
        let localIds = Set(local.map(\.id))
        let extra = gmail.filter { !localIds.contains($0.id) }
            .sorted(by: newestFirst).prefix(limit)
        guard !extra.isEmpty else { return local }
        return (local.prefix(limit - extra.count) + extra).sorted(by: newestFirst)
    }

    private static func newestFirst(_ a: MailThread, _ b: MailThread) -> Bool {
        a.lastDate != b.lastDate ? a.lastDate > b.lastDate : a.id > b.id
    }
}
