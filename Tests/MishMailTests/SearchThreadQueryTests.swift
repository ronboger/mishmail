import XCTest
import GRDB

/// `SearchThreadQuery` is the committed-search thread query that
/// `MailStore.reloadThreads` runs. These tests execute the production SQL
/// against a migrated in-memory database, one operator at a time.
final class SearchThreadQueryTests: XCTestCase {

    // MARK: - Fixtures

    static let account = "a@x.com"
    static let otherAccount = "b@y.com"

    private func makeDB() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)
        try q.write { db in
            for id in [Self.account, Self.otherAccount] {
                try Account(id: id, displayName: "A", historyId: nil,
                            lastSyncAt: nil, senderName: "").insert(db)
            }
        }
        return q
    }

    private static func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    /// One message of a seeded thread.
    struct Msg {
        var from = "Fred <fred@x.com>"
        var to = "me@x.com"
        var cc = ""
        var bcc = ""
        var date: Date = SearchThreadQueryTests.day(2026, 7, 10)
        var messageId: String?
        var attachments: [String] = []
    }

    /// Insert a thread and its messages. `lastDate` is the newest message.
    @discardableResult
    private func seed(_ db: Database, _ id: String,
                      account: String = SearchThreadQueryTests.account,
                      subject: String = "Hello",
                      fromDisplay: String = "Fred",
                      fromEmail: String = "fred@x.com",
                      labelIds: String = "INBOX",
                      userLabels: [String] = [],
                      isUnread: Bool = false,
                      hasAttachment: Bool = false,
                      inDrafts: Bool = false,
                      snoozeUntil: Date? = nil,
                      messages: [Msg] = [Msg()],
                      edit: (inout MailThread) -> Void = { _ in }) throws -> MailThread {
        let prefix = account == Self.account ? "a" : "b"
        let lastDate = messages.map(\.date).max() ?? Date()
        var t = MailThread(
            id: "\(prefix):\(id)", accountId: account, gmailThreadId: id,
            subject: subject, snippet: "sn", fromDisplay: fromDisplay,
            lastDate: lastDate, isUnread: isUnread, isStarred: false,
            inInbox: false, inTrash: false,
            labelIds: labelIds, snoozeUntil: snoozeUntil, participants: fromDisplay,
            messageCount: messages.count, hasAttachment: hasAttachment,
            reminderAt: nil)
        t.syncFlagsFromLabelIds()
        t.inTrash = t.labels.contains("TRASH")
        t.inDrafts = inDrafts
        t.fromEmail = fromEmail
        edit(&t)
        try t.insert(db)
        for (i, m) in messages.enumerated() {
            let mid = "\(t.id):m\(i)"
            try Message(
                id: mid, accountId: account, gmailId: "\(id)m\(i)",
                threadId: t.id, fromHeader: m.from, toHeader: m.to,
                ccHeader: m.cc, bccHeader: m.bcc, subject: subject, date: m.date,
                snippet: "sn", bodyText: "body", bodyHTML: nil,
                messageIdHeader: m.messageId ?? "<\(id)-\(i)@x>", referencesHeader: "",
                labelIds: labelIds, isUnread: isUnread,
                hasAttachment: !m.attachments.isEmpty).insert(db)
            for name in m.attachments {
                let row = AttachmentRow(
                    id: nil, messageId: mid, gmailAttachmentId: "att-\(name)",
                    filename: name, mimeType: "application/octet-stream", size: 10)
                try row.insert(db)
            }
        }
        for label in userLabels {
            try ThreadLabel(threadId: t.id, labelId: label).insert(db)
        }
        return t
    }

    private func ids(_ db: Database, _ search: String,
                     _ context: SearchThreadQuery.Context = .init(),
                     limit: Int = 500) throws -> [String] {
        try SearchThreadQuery.fetch(search: search, db: db, context: context,
                                    limit: limit).map(\.id)
    }

    private func label(_ name: String, _ gmailId: String,
                       account: String = SearchThreadQueryTests.account) -> LabelRow {
        LabelRow(id: "\(account):\(gmailId)", accountId: account,
                 gmailLabelId: gmailId, name: name, type: "user", color: nil)
    }

    // MARK: - Text and scope

    func testTextMatchesSubjectAndHidesTrashAndSpam() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Invoice from Acme")
            try seed(db, "t2", subject: "Invoice reminder", labelIds: "TRASH")
            try seed(db, "t3", subject: "Invoice offer", labelIds: "SPAM")
            try seed(db, "t4", subject: "Lunch plans")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "invoice"), ["a:t1"])
            XCTAssertEqual(try ids(db, "invoice in:trash"), ["a:t2"])
            XCTAssertEqual(try ids(db, "invoice in:spam"), ["a:t3"])
            XCTAssertEqual(try ids(db, "invoice in:anywhere").sorted(),
                           ["a:t1", "a:t2", "a:t3"])
            XCTAssertEqual(try ids(db, "zzqqxx"), [])
        }
    }

    /// An operator nobody knows stays plain text: the words go to full-text
    /// search, they are never dropped.
    func testUnknownOperatorIsPlainText() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "bigger 5M files")
            try seed(db, "t2", subject: "Lunch plans")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "bigger:5M"), ["a:t1"])
        }
    }

    /// A Gmail operator with no local data does not hide the other matches,
    /// and alone it does not list all mail.
    func testGmailOnlyOperatorIsIgnoredLocally() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Invoice")
            try seed(db, "t2", subject: "Lunch plans")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "invoice larger:5M"), ["a:t1"])
            XCTAssertEqual(try ids(db, "larger:5M"), [])
        }
    }

    func testAccountScope() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Invoice one")
            try seed(db, "t2", account: Self.otherAccount, subject: "Invoice two")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "invoice").sorted(), ["a:t1", "b:t2"])
            XCTAssertEqual(try ids(db, "invoice", .init(accountId: Self.otherAccount)),
                           ["b:t2"])
        }
    }

    func testOrderIsNewestFirstWithIdTieBreakAndLimit() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Report", messages: [Msg(date: Self.day(2026, 7, 1))])
            try seed(db, "t2", subject: "Report", messages: [Msg(date: Self.day(2026, 7, 3))])
            try seed(db, "t3", subject: "Report", messages: [Msg(date: Self.day(2026, 7, 3))])
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "report"), ["a:t3", "a:t2", "a:t1"])
            XCTAssertEqual(try ids(db, "report", limit: 2), ["a:t3", "a:t2"])
        }
    }

    // MARK: - People and subject

    func testFromMatchesDisplayNameEmailAndOlderMessageHeader() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", fromDisplay: "Alice Smith", fromEmail: "alice@corp.com",
                     messages: [Msg(from: "Alice Smith <alice@corp.com>")])
            // Newest sender is Bob; Carol wrote an older message.
            try seed(db, "t2", fromDisplay: "Bob", fromEmail: "bob@corp.com",
                     messages: [Msg(from: "Carol <carol@corp.com>", date: Self.day(2026, 7, 1)),
                                Msg(from: "Bob <bob@corp.com>", date: Self.day(2026, 7, 2))])
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "from:alice"), ["a:t1"])
            XCTAssertEqual(try ids(db, "from:\"alice smith\""), ["a:t1"])
            XCTAssertEqual(try ids(db, "from:alice@corp.com"), ["a:t1"])
            XCTAssertEqual(try ids(db, "from:carol@corp.com"), ["a:t2"])
            XCTAssertEqual(try ids(db, "from:nobody"), [])
        }
    }

    func testToMatchesToCcAndBcc() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", messages: [Msg(to: "dan@corp.com")])
            try seed(db, "t2", messages: [Msg(cc: "Dan <dan@corp.com>")])
            try seed(db, "t3", messages: [Msg(bcc: "dan@corp.com")])
            try seed(db, "t4", messages: [Msg(to: "erin@corp.com")])
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "to:dan").sorted(), ["a:t1", "a:t2", "a:t3"])
        }
    }

    func testSubjectOperator() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Q3 numbers final")
            try seed(db, "t2", subject: "Lunch plans")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "subject:\"q3 numbers\""), ["a:t1"])
            XCTAssertEqual(try ids(db, "subject:lunch"), ["a:t2"])
        }
    }

    // MARK: - State

    func testUnreadAndReadWithKeepIds() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", isUnread: true)
            try seed(db, "t2", isUnread: false)
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "is:unread"), ["a:t1"])
            XCTAssertEqual(try ids(db, "is:read"), ["a:t2"])
            XCTAssertEqual(try ids(db, "is:unread", .init(keepIds: ["a:t2"])).sorted(),
                           ["a:t1", "a:t2"])
        }
    }

    func testStarredWithStarKeepIds() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", labelIds: "INBOX STARRED")
            try seed(db, "t2")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "is:starred"), ["a:t1"])
            XCTAssertEqual(try ids(db, "is:starred", .init(starKeepIds: ["a:t2"])).sorted(),
                           ["a:t1", "a:t2"])
        }
    }

    func testHasAttachment() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", hasAttachment: true)
            try seed(db, "t2")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "has:attachment"), ["a:t1"])
        }
    }

    // MARK: - Dates

    /// Single-message threads: the message date is the thread date.
    func testAfterAndBeforeOnSingleMessageThreads() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "june", messages: [Msg(date: Self.day(2026, 6, 20))])
            try seed(db, "july", messages: [Msg(date: Self.day(2026, 7, 10))])
            try seed(db, "aug", messages: [Msg(date: Self.day(2026, 8, 5))])
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "after:2026/07/01"), ["a:aug", "a:july"])
            XCTAssertEqual(try ids(db, "before:2026/07/01"), ["a:june"])
            XCTAssertEqual(try ids(db, "after:2026/07/01 before:2026/08/01"), ["a:july"])
            // The lower bound is inclusive, the upper bound exclusive.
            XCTAssertEqual(try ids(db, "after:2026/07/10 before:2026/07/11"), ["a:july"])
            XCTAssertEqual(try ids(db, "before:2026/07/10"), ["a:june"])
        }
    }

    // MARK: - Labels

    func testLabelNameResolvesToUserLabelIds() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", userLabels: ["Label_7"])
            try seed(db, "t2", userLabels: ["Label_8"])
            try seed(db, "t3")
        }
        let context = SearchThreadQuery.Context(
            labels: [label("Work", "Label_7"), label("Receipts", "Label_8")])
        try q.read { db in
            XCTAssertEqual(try ids(db, "label:work", context), ["a:t1"])
            XCTAssertEqual(try ids(db, "label:RECEIPTS", context), ["a:t2"])
            // Both labels must be present.
            XCTAssertEqual(try ids(db, "label:work label:receipts", context), [])
        }
    }

    /// Both accounts have a `Label_1`; only account A calls it Work.
    func testLabelDoesNotMatchTheSameIdInAnotherAccount() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", userLabels: ["Label_1"])
            try seed(db, "t2", account: Self.otherAccount, userLabels: ["Label_1"])
            try seed(db, "t3", account: Self.otherAccount, userLabels: ["Label_5"])
        }
        let work = label("Work", "Label_1")
        let travel = label("Travel", "Label_1", account: Self.otherAccount)
        let otherWork = label("work", "Label_5", account: Self.otherAccount)
        try q.read { db in
            XCTAssertEqual(try ids(db, "label:work", .init(labels: [work, travel])), ["a:t1"])
            XCTAssertEqual(try ids(db, "label:travel", .init(labels: [work, travel])), ["b:t2"])
            // The same name in both accounts matches both, each by its own id.
            XCTAssertEqual(
                try ids(db, "label:work", .init(labels: [work, travel, otherWork])).sorted(),
                ["a:t1", "b:t3"])
        }
    }

    /// The unified Labels chip: a bare id plus the name on the chip.
    func testLabelChipMatchesTheAccountThatOwnsTheName() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", userLabels: ["Label_1"])
            try seed(db, "t2", account: Self.otherAccount, userLabels: ["Label_1"])
            try seed(db, "t3")
        }
        let rows = [label("Work", "Label_1"),
                    label("Travel", "Label_1", account: Self.otherAccount)]
        func chip(_ name: String?, exclude: Bool = false) throws -> [String] {
            let pairs = AccountLabel.matching(chipLabelId: "Label_1", name: name, in: rows)
            return try q.read { db in
                try AccountLabel.filter(MailThread.all(), anyOf: pairs, exclude: exclude)
                    .fetchAll(db).map(\.id).sorted()
            }
        }
        XCTAssertEqual(try chip("Work"), ["a:t1"])
        XCTAssertEqual(try chip("Travel"), ["b:t2"])
        XCTAssertEqual(try chip("Work", exclude: true), ["a:t3", "b:t2"])
        // Renamed since the view was saved: the id is all that is left.
        XCTAssertEqual(try chip("Old name"), ["a:t1", "b:t2"])
        XCTAssertTrue(AccountLabel.matching(chipLabelId: "SENT", name: "Sent", in: rows).isEmpty)
    }

    func testUnknownLabelNameFallsBackToSystemLabel() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", labelIds: "INBOX STARRED")
            try seed(db, "t2", labelIds: "SENT")
            try seed(db, "t3", labelIds: "INBOX IMPORTANT")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "label:starred"), ["a:t1"])
            XCTAssertEqual(try ids(db, "label:starred", .init(starKeepIds: ["a:t2"])).sorted(),
                           ["a:t1", "a:t2"])
            XCTAssertEqual(try ids(db, "label:sent"), ["a:t2"])
            XCTAssertEqual(try ids(db, "label:important"), ["a:t3"])
            XCTAssertEqual(try ids(db, "label:nosuchlabel"), [])
        }
    }

    func testLabelSearchForm() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", userLabels: ["Label_7"])
            try seed(db, "t2", userLabels: ["Label_8"])
            try seed(db, "t3", account: Self.otherAccount, userLabels: ["Label_9"])
        }
        let context = SearchThreadQuery.Context(labels: [
            label("Deal Flow", "Label_7"), label("Work/Q3 Plans", "Label_8"),
            label("deal-flow", "Label_9", account: Self.otherAccount)])
        try q.read { db in
            XCTAssertEqual(try ids(db, "label:deal-flow", context).sorted(), ["a:t1", "b:t3"])
            XCTAssertEqual(try ids(db, "label:\"Deal Flow\"", context).sorted(), ["a:t1", "b:t3"])
            XCTAssertEqual(try ids(db, "label:work-q3-plans", context), ["a:t2"])
            XCTAssertEqual(try ids(db, "label:deal", context), [])
            XCTAssertEqual(try ids(db, "-label:deal-flow", context), ["a:t2"])
        }
    }

    // MARK: - Mailboxes, me, cc, filename

    func testInInboxSentAndDrafts() throws {
        let q = try makeDB()
        let later = Date().addingTimeInterval(3600)
        try q.write { db in
            try seed(db, "t1", subject: "Plan", labelIds: "INBOX")
            try seed(db, "t2", subject: "Plan", labelIds: "SENT")
            try seed(db, "t3", subject: "Plan", labelIds: "DRAFT", inDrafts: true)
            try seed(db, "t4", subject: "Plan", labelIds: "INBOX SPAM")
            try seed(db, "t5", subject: "Plan", labelIds: "", snoozeUntil: later)
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "in:inbox"), ["a:t1"])
            XCTAssertEqual(try ids(db, "in:inbox plan"), ["a:t1"])
            XCTAssertEqual(try ids(db, "in:sent"), ["a:t2"])
            XCTAssertEqual(try ids(db, "in:drafts"), ["a:t3"])
            XCTAssertEqual(try ids(db, "label:drafts"), ["a:t3"])
            XCTAssertEqual(try ids(db, "in:snoozed"), ["a:t5"])
            XCTAssertEqual(try ids(db, "plan -in:inbox").sorted(), ["a:t2", "a:t3", "a:t5"])
            XCTAssertEqual(try ids(db, "in:inbox in:anywhere").sorted(), ["a:t1", "a:t4"])
            XCTAssertEqual(try ids(db, "in:anywhere -in:spam -in:snoozed").sorted(),
                           ["a:t1", "a:t2", "a:t3"])
        }
    }

    func testMeIsTheAccountOrItsAlias() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", fromDisplay: "A", fromEmail: Self.account,
                     messages: [Msg(from: "A <\(Self.account)>", to: "bob@corp.com")])
            try seed(db, "t2", messages: [Msg(to: "Bob <bob@corp.com>, <A@X.com>")])
            try seed(db, "t3", messages: [Msg(from: "Alias <hi@brand.com>", to: "team@corp.com")])
            // "me" inside a word or a longer address is not me.
            try seed(db, "t4", fromDisplay: "James", fromEmail: "james@corp.com",
                     messages: [Msg(from: "James <james@corp.com>", to: "aa@x.com")])
            // The alias belongs to account A only.
            try seed(db, "t5", account: Self.otherAccount,
                     messages: [Msg(from: "hi@brand.com", to: "x@corp.com")])
        }
        let context = SearchThreadQuery.Context(
            ownAliases: [Self.account: [Self.account, "Hi@brand.com"]])
        try q.read { db in
            XCTAssertEqual(try ids(db, "from:me"), ["a:t1"])
            XCTAssertEqual(try ids(db, "from:me", context).sorted(), ["a:t1", "a:t3"])
            XCTAssertEqual(try ids(db, "to:me", context), ["a:t2"])
            XCTAssertEqual(try ids(db, "-from:me", context).sorted(), ["a:t2", "a:t4", "b:t5"])
        }
    }

    func testCcAndBccMatchOnlyTheirHeader() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", messages: [Msg(to: "dan@corp.com")])
            try seed(db, "t2", messages: [Msg(cc: "Dan <dan@corp.com>")])
            try seed(db, "t3", messages: [Msg(bcc: "dan@corp.com")])
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "cc:dan"), ["a:t2"])
            XCTAssertEqual(try ids(db, "bcc:dan"), ["a:t3"])
            XCTAssertEqual(try ids(db, "-cc:dan").sorted(), ["a:t1", "a:t3"])
        }
    }

    func testFilename() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", hasAttachment: true, messages: [Msg(attachments: ["Q3_plan.pdf"])])
            try seed(db, "t2", hasAttachment: true, messages: [Msg(attachments: ["Q3-plan.xlsx"])])
            try seed(db, "t3")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "filename:pdf"), ["a:t1"])
            // "_" is a character here, not LIKE's wildcard.
            XCTAssertEqual(try ids(db, "filename:q3_plan"), ["a:t1"])
            XCTAssertEqual(try ids(db, "has:attachment -filename:pdf"), ["a:t2"])
        }
    }

    // MARK: - Negation and relative dates

    func testExcludedWordsAndPhrases() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Report final copy")
            try seed(db, "t2", subject: "Report article")
            try seed(db, "t3", subject: "Report copy, not final")
            try seed(db, "t4", subject: "Lunch")
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "report -lunch").sorted(), ["a:t1", "a:t2", "a:t3"])
            XCTAssertEqual(try ids(db, "report -art").sorted(), ["a:t1", "a:t2", "a:t3"])
            XCTAssertEqual(try ids(db, "report -article").sorted(), ["a:t1", "a:t3"])
            XCTAssertEqual(try ids(db, "report -\"final copy\"").sorted(), ["a:t2", "a:t3"])
            XCTAssertEqual(try ids(db, "-report"), ["a:t4"])
            XCTAssertEqual(try ids(db, "-subject:report"), ["a:t4"])
            // A dash inside or beside words is only punctuation.
            XCTAssertEqual(try ids(db, "report - final").sorted(), ["a:t1", "a:t3"])
        }
    }

    func testOlderAndNewerThan() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "new", messages: [Msg(date: Date().addingTimeInterval(-3600))])
            try seed(db, "old", messages: [Msg(date: Date().addingTimeInterval(-40 * 86_400))])
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "newer_than:2d"), ["a:new"])
            XCTAssertEqual(try ids(db, "older_than:1m"), ["a:old"])
            XCTAssertEqual(try ids(db, "older_than:1y"), [])
        }
    }

    // MARK: - Search all of Gmail

    /// Gmail matched the body, which the local index does not have.
    func testGmailMatchesJoinTheLocalOnes() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Invoice", messages: [Msg(date: Self.day(2026, 7, 3))])
            try seed(db, "t2", subject: "Hello", messages: [Msg(date: Self.day(2026, 7, 5))])
            try seed(db, "t3", account: Self.otherAccount, subject: "Hi",
                     messages: [Msg(date: Self.day(2026, 7, 1))])
            try seed(db, "t4", subject: "Lunch")
        }
        let found = ["a:t2", "b:t3", "a:t1", "a:missing"]
        try q.read { db in
            XCTAssertEqual(try ids(db, "invoice"), ["a:t1"])
            XCTAssertEqual(try ids(db, "invoice", .init(gmailMatchIds: found)),
                           ["a:t2", "a:t1", "b:t3"])
            XCTAssertEqual(
                try ids(db, "invoice", .init(accountId: Self.account, gmailMatchIds: found)),
                ["a:t2", "a:t1"])
        }
    }

    func testGmailMatchesRespectTrashSpamAndTriage() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", labelIds: "TRASH")
            try seed(db, "t2", labelIds: "SPAM")
            try seed(db, "t3", labelIds: "Label_1")
            try seed(db, "t4", labelIds: "INBOX", isUnread: true)
        }
        let found = ["a:t1", "a:t2", "a:t3", "a:t4"]
        try q.read { db in
            func run(_ search: String, keep: [String] = []) throws -> [String] {
                try ids(db, search, .init(keepIds: keep, gmailMatchIds: found)).sorted()
            }
            XCTAssertEqual(try run("zzz"), ["a:t3", "a:t4"])
            XCTAssertEqual(try run("zzz in:trash"), ["a:t1"])
            XCTAssertEqual(try run("zzz in:spam"), ["a:t2"])
            XCTAssertEqual(try run("zzz in:anywhere"), found)
            XCTAssertEqual(try run("zzz in:inbox"), ["a:t4"])
            XCTAssertEqual(try run("zzz is:unread"), ["a:t4"])
            XCTAssertEqual(try run("zzz is:unread", keep: ["a:t3"]), ["a:t3", "a:t4"])
        }
    }

    /// The local filter ignores `larger:`, so once Gmail answered, only its
    /// matches are results.
    func testGmailMatchesReplaceLocalOnesForAGmailOnlyOperator() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Invoice small")
            try seed(db, "t2", subject: "Invoice big")
        }
        try q.read { db in
            let context = SearchThreadQuery.Context(gmailMatchIds: ["a:t2"])
            XCTAssertEqual(try ids(db, "invoice larger:5M", context), ["a:t2"])
            XCTAssertEqual(try ids(db, "larger:5M", context), ["a:t2"])
        }
    }

    /// A full window of newer local matches must not cut Gmail's older ones,
    /// and many ids must not pass SQLite's variable limit.
    func testGmailMatchesSurviveAFullWindowAndManyIds() throws {
        let q = try makeDB()
        try q.write { db in
            for i in 0..<20 {
                try seed(db, "n\(i)", subject: "Report", messages: [Msg(date: Self.day(2026, 7, 10))])
            }
            try seed(db, "old", subject: "Hello", messages: [Msg(date: Self.day(2020, 1, 1))])
        }
        let found = (0..<40_000).map { "a:x\($0)" } + ["a:old"]
        try q.read { db in
            let got = try ids(db, "report", .init(gmailMatchIds: found), limit: 10)
            XCTAssertEqual(got.count, 10)
            XCTAssertEqual(got.last, "a:old")
        }
    }

    // MARK: - Query plans

    /// Every operator reads its table through an index: no full scan of
    /// message, attachment or thread_label. The mailbox and label operators
    /// also walk threads in date order and stop at the limit; the header
    /// operators sort their matches, as `from:` and text always did.
    func testOperatorsUseIndexes() throws {
        let q = try makeDB()
        let context = SearchThreadQuery.Context(
            labels: [label("Work", "Label_1")], ownAliases: [Self.account: ["hi@brand.com"]])
        try q.read { db in
            for search in ["from:me", "to:me", "cc:dan", "filename:pdf", "label:work",
                           "-label:work", "-from:bob", "in:inbox", "in:sent", "in:drafts",
                           "report -draft"] {
                let request = try SearchThreadQuery.request(
                    search: search, db: db, context: context)
                    .order(Column("lastDate").desc, Column("id").desc).limit(300)
                let prepared = try request.makePreparedRequest(db, forSingleResult: false)
                let plan = try Row.fetchAll(
                    db, sql: "EXPLAIN QUERY PLAN " + prepared.statement.sql,
                    arguments: prepared.statement.arguments)
                    .map { $0["detail"] as String }
                for table in ["message", "attachment", "thread_label"] {
                    XCTAssertFalse(
                        plan.contains { $0 == "SCAN \(table)" }, "\(search): \(plan)")
                }
                guard search.hasPrefix("in:") || search.hasPrefix("label:") else { continue }
                XCTAssertFalse(plan.contains { $0 == "USE TEMP B-TREE FOR ORDER BY" },
                               "\(search) sorts every match: \(plan)")
            }
        }
    }

    // MARK: - Combination

    func testOperatorsCombineWithText() throws {
        let q = try makeDB()
        try q.write { db in
            try seed(db, "t1", subject: "Flight to SFO", fromDisplay: "Carol",
                     isUnread: true, hasAttachment: true)
            try seed(db, "t2", subject: "Flight to JFK", fromDisplay: "Carol")
            try seed(db, "t3", subject: "Flight to SFO", fromDisplay: "Dave",
                     isUnread: true, hasAttachment: true)
        }
        try q.read { db in
            XCTAssertEqual(try ids(db, "from:carol has:attachment is:unread flight sfo"),
                           ["a:t1"])
        }
    }
}
