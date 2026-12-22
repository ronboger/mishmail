import Foundation
import GRDB

/// What happens to snoozed threads when their date passes, and which edits
/// end a snooze. The database side of `MailStore.fireDueSnoozes`.
enum SnoozeWake {
    struct Due {
        /// Go back to the inbox, here and on Gmail.
        var wake: [MailThread] = []
        /// In Trash or Spam: the snooze ends, the thread stays where it is.
        var discard: [MailThread] = []
    }

    static func due(_ db: Database, now: Date) throws -> Due {
        let rows = try MailThread
            .filter(Column("snoozeUntil") != nil && Column("snoozeUntil") <= now)
            .fetchAll(db)
        var due = Due()
        for thread in rows {
            if thread.inTrash || thread.inSpam {
                due.discard.append(thread)
            } else {
                due.wake.append(thread)
            }
        }
        return due
    }

    /// Checked again per row: the user can move the thread out of Trash or
    /// Spam between the read and this write.
    static func discard(_ db: Database, threadIds: [String], now: Date) throws {
        for id in threadIds {
            try db.execute(sql: """
                UPDATE thread SET snoozeUntil = NULL
                WHERE id = ? AND snoozeUntil <= ? AND (inTrash = 1 OR inSpam = 1)
                """, arguments: [id, now])
        }
    }

    /// The wake date an edit cleared, or nil when it cleared none.
    static func endedSnooze(from old: MailThread, to updated: MailThread) -> Date? {
        updated.snoozeUntil == nil ? old.snoozeUntil : nil
    }
}
