import XCTest
import GRDB

/// Due snoozes, and the snooze of a thread whose archive, trash or spam edit
/// Gmail rejected.
final class SnoozeWakeTests: XCTestCase {
    private let account = "ron@x.com"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeDB(_ threads: [(id: String, labels: String, snooze: Date?)]) throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)
        try q.write { db in
            try Account(id: self.account, displayName: "P", historyId: nil,
                        lastSyncAt: nil, senderName: "").save(db)
            for (id, labels, snooze) in threads {
                let threadId = "\(self.account):\(id)"
                try Message(id: "\(self.account):m-\(id)", accountId: self.account,
                            gmailId: "m-\(id)", threadId: threadId, fromHeader: "a@b.com",
                            toHeader: self.account, ccHeader: "", bccHeader: "",
                            subject: "Hello", date: self.now, snippet: "", bodyText: "",
                            bodyHTML: nil, messageIdHeader: "", referencesHeader: "",
                            labelIds: labels, isUnread: false,
                            hasAttachment: false).insert(db)
                try SyncEngine.deriveThreads(db, for: [threadId], accountId: self.account)
                try db.execute(sql: "UPDATE thread SET snoozeUntil = ? WHERE id = ?",
                               arguments: [snooze, threadId])
            }
        }
        return q
    }

    private func thread(_ q: DatabaseQueue, _ id: String) throws -> MailThread {
        try XCTUnwrap(try q.read { try MailThread.fetchOne($0, key: "\(self.account):\(id)") })
    }

    func testDueThreadsInTrashOrSpamAreNotWoken() throws {
        let past = now.addingTimeInterval(-60)
        let q = try makeDB([
            ("due", "Label_1", past),
            ("trashed", "TRASH", past),
            ("spam", "SPAM", past),
            ("later", "Label_1", now.addingTimeInterval(60)),
            ("plain", "INBOX", nil),
        ])
        let due = try q.read { try SnoozeWake.due($0, now: self.now) }
        XCTAssertEqual(due.wake.map(\.gmailThreadId), ["due"])
        XCTAssertEqual(Set(due.discard.map(\.gmailThreadId)), ["trashed", "spam"])

        try q.write {
            try SnoozeWake.discard($0, threadIds: due.discard.map(\.id), now: self.now)
        }
        XCTAssertNil(try thread(q, "trashed").snoozeUntil)
        XCTAssertTrue(try thread(q, "trashed").inTrash)
        XCTAssertNil(try thread(q, "spam").snoozeUntil)
        XCTAssertFalse(try thread(q, "spam").inInbox)
    }

    func testDiscardLeavesAThreadThatLeftTheTrash() throws {
        let past = now.addingTimeInterval(-60)
        let q = try makeDB([("t", "Label_1", past)])
        try q.write {
            try SnoozeWake.discard($0, threadIds: ["\(self.account):t"], now: self.now)
        }
        XCTAssertEqual(try thread(q, "t").snoozeUntil, past)
    }

    /// Gmail said no: the thread is archived mail again, and its snooze is
    /// not lost with the revert.
    func testRejectedEditRestoresTheSnooze() throws {
        let until = now.addingTimeInterval(3600)
        for action: ThreadUndo.Action in [.archive, .trash, .spam] {
            let q = try makeDB([("t", "Label_1", until)])
            let original = try thread(q, "t")
            let acted = ThreadUndo.plan(action, original: original).acted
            let ended = SnoozeWake.endedSnooze(from: original, to: acted)
            XCTAssertEqual(ended, until)
            try q.write { db in
                try OptimisticThreadWrite.updateChangedColumns(db, from: original, to: acted)
                try OptimisticThreadWrite.rederiveOrDelete(
                    db, threadId: original.id, accountId: self.account,
                    endedSnooze: ended, now: self.now)
            }
            let row = try thread(q, "t")
            XCTAssertEqual(row.snoozeUntil, until, "\(action)")
            XCTAssertFalse(row.inTrash)
            XCTAssertFalse(row.inSpam)
        }
    }

    /// A past date would wake again on every tick, and INBOX mail is awake.
    func testRejectedEditDoesNotRestoreAPastOrAwakeSnooze() throws {
        let q = try makeDB([("old", "Label_1", nil), ("awake", "INBOX", nil)])
        try q.write { db in
            try OptimisticThreadWrite.rederiveOrDelete(
                db, threadId: "\(self.account):old", accountId: self.account,
                endedSnooze: self.now.addingTimeInterval(-1), now: self.now)
            try OptimisticThreadWrite.rederiveOrDelete(
                db, threadId: "\(self.account):awake", accountId: self.account,
                endedSnooze: self.now.addingTimeInterval(60), now: self.now)
        }
        XCTAssertNil(try thread(q, "old").snoozeUntil)
        XCTAssertNil(try thread(q, "awake").snoozeUntil)
    }

    func testSnoozedCountLeavesOutSpam() throws {
        let until = Date().addingTimeInterval(3600)
        let q = try makeDB([("a", "Label_1", until), ("b", "SPAM", until)])
        let (counts, _) = try q.read { db in
            try SidebarCounts.fetch(db: db, activeAccount: nil, badgeAccount: nil)
        }
        XCTAssertEqual(counts["snoozed"], 1)
        XCTAssertFalse(SidebarCounts.memberships(of: try thread(q, "b")).contains("snoozed"))
    }
}
