import XCTest
import GRDB

final class DatabaseMigrationTests: XCTestCase {

    /// A fresh (in-memory) database migrates cleanly through every version.
    func testFreshDatabaseMigrates() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)
        try q.read { db in
            for table in ["account", "thread", "message", "label", "snippet",
                          "attachment", "savedView", "scheduledSend"] {
                XCTAssertTrue(try db.tableExists(table), "missing table \(table)")
            }
            XCTAssertTrue(try db.tableExists("message_fts"))
            XCTAssertTrue(try db.tableExists("vipSender"), "v11 must add vipSender")
            XCTAssertTrue(try db.tableExists("vipSenderGroup"), "v34 must add vipSenderGroup")
            XCTAssertTrue(try db.tableExists("pendingThreadOp"), "v39 must add pendingThreadOp")
            XCTAssertTrue(try db.tableExists("localDraft"), "v39 must add localDraft")
            let messageCols = try db.columns(in: "message").map(\.name)
            XCTAssertTrue(messageCols.contains("bccHeader"), "v4 must add bccHeader")
            XCTAssertTrue(messageCols.contains("hasAttachment"))
            XCTAssertTrue(messageCols.contains("senderAuth"), "v29 must add senderAuth")
            XCTAssertTrue(messageCols.contains("listUnsubscribe"), "v37 must add listUnsubscribe")
            XCTAssertTrue(messageCols.contains("listUnsubscribePost"), "v37 must add listUnsubscribePost")
            XCTAssertTrue(messageCols.contains("replyToHeader"), "v43 must add replyToHeader")
            XCTAssertTrue(messageCols.contains("deliveredTo"), "v47 must add deliveredTo")
            let chatCols = try db.columns(in: "chatMessage").map(\.name)
            XCTAssertTrue(chatCols.contains("thinkingBlocksJSON"),
                          "v38 must add thinkingBlocksJSON")
            let accountCols = try db.columns(in: "account").map(\.name)
            XCTAssertTrue(accountCols.contains("senderName"), "v3 must add senderName")
            let threadCols = try db.columns(in: "thread").map(\.name)
            for name in ["inSent", "inDrafts", "inPromotions", "inSocial", "fromEmail"] {
                XCTAssertTrue(threadCols.contains(name), "v16 must add \(name)")
            }
            XCTAssertTrue(threadCols.contains("inSpam"), "v19 must add inSpam")
            let ftsSQL = try String.fetchOne(db, sql:
                "SELECT sql FROM sqlite_master WHERE name = 'message_fts'") ?? ""
            let ftsLower = ftsSQL.lowercased()
            XCTAssertFalse(ftsLower.contains("bodytext"),
                           "v17 FTS must omit bodyText")
            // v33: subject + fromHeader + toHeader + ccHeader (not body).
            for col in ["subject", "fromheader", "toheader", "ccheader"] {
                XCTAssertTrue(ftsLower.contains(col),
                              "v33 FTS must index \(col); got: \(ftsSQL)")
            }
            XCTAssertTrue(try db.tableExists("message_fts_vocab"),
                          "v31/v33 must keep message_fts_vocab")
            // v18 composite indexes for hot list queries (flag + inTrash + lastDate).
            for name in [
                "thread_on_inInbox_inTrash_lastDate",
                "thread_on_inDrafts_inTrash_lastDate",
                "thread_on_inSent_inTrash_lastDate",
                "thread_on_inPromotions_inTrash_lastDate",
                "thread_on_inSocial_inTrash_lastDate",
                "thread_on_isStarred_inTrash_lastDate",
                "thread_on_accountId_lastDate",
            ] {
                let exists = try Bool.fetchOne(db, sql:
                    "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?",
                    arguments: [name]) ?? false
                XCTAssertTrue(exists, "v18 must create index \(name)")
            }
            let scheduledCols = try db.columns(in: "scheduledSend").map(\.name)
            XCTAssertTrue(scheduledCols.contains("fromEmail"),
                          "v20 must add fromEmail on scheduledSend")
            XCTAssertTrue(scheduledCols.contains("messageId"),
                          "v40 must add stable messageId on scheduledSend")
            XCTAssertTrue(scheduledCols.contains("attemptedMessageId"),
                          "v48 must add attemptedMessageId on scheduledSend")
            let localDraftCols = try db.columns(in: "localDraft").map(\.name)
            XCTAssertTrue(localDraftCols.contains("missingAttachmentsJSON"),
                          "v48 must add missingAttachmentsJSON on localDraft")
            let updateTriggerSQL = try String.fetchOne(db, sql:
                "SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = '__message_fts_au'") ?? ""
            XCTAssertTrue(updateTriggerSQL.contains("AFTER UPDATE OF subject, fromHeader, toHeader, ccHeader"),
                          "v40 must limit FTS updates to indexed columns")
            // v21 partial indexes for SidebarCounts COUNT(*) paths.
            for name in [
                "thread_unread_primary_inbox",
                "thread_unread_promotions",
                "thread_unread_social",
                "thread_starred_active",
                "thread_drafts_active",
            ] {
                let exists = try Bool.fetchOne(db, sql:
                    "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?",
                    arguments: [name]) ?? false
                XCTAssertTrue(exists, "v21 must create index \(name)")
            }
            // v22: reminders + snoozed (were full scans after v21).
            for name in ["thread_has_reminder", "thread_snoozed_active"] {
                let exists = try Bool.fetchOne(db, sql:
                    "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?",
                    arguments: [name]) ?? false
                XCTAssertTrue(exists, "v22 must create index \(name)")
            }
            XCTAssertTrue(try db.tableExists("thread_label"), "v23")
            XCTAssertTrue(try db.tableExists("message_body"), "v24")
            let threadColsV23 = try db.columns(in: "thread").map(\.name)
            XCTAssertTrue(threadColsV23.contains("allFromEmails"), "v23")
            XCTAssertTrue(threadColsV23.contains("lastInboundDate"), "v25")
            let inboundIdx = try Bool.fetchOne(db, sql:
                "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?",
                arguments: ["thread_on_inInbox_inTrash_lastInboundDate"]) ?? false
            XCTAssertTrue(inboundIdx, "v25 must create lastInboundDate list index")
            let snippetCols = try db.columns(in: "snippet").map(\.name)
            XCTAssertTrue(snippetCols.contains("accountIdsJSON"),
                          "v26 must add accountIdsJSON on snippet")
            let attachmentCols = try db.columns(in: "attachment").map(\.name)
            XCTAssertTrue(attachmentCols.contains("contentId"),
                          "v28 must add contentId on attachment")
            XCTAssertTrue(try db.tableExists("threadSummary"), "v32 must add threadSummary")
            let summaryCols = try db.columns(in: "threadSummary").map(\.name)
            for name in ["threadId", "summary", "model", "updatedAt"] {
                XCTAssertTrue(summaryCols.contains(name), "v32 must add \(name)")
            }
        }
    }

    /// A database created before v4 (real upgrade path) keeps its rows and
    /// gains the new column with its default.
    func testUpgradeFromV3PreservesMessages() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v3")
        try q.write { db in
            try db.execute(sql: "INSERT INTO account (id, displayName, senderName) VALUES ('ron@x.com', 'Personal', '')")
            try db.execute(sql: """
                INSERT INTO message (id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, subject, date, snippet, bodyText, messageIdHeader,
                    referencesHeader, labelIds, isUnread, hasAttachment)
                VALUES ('ron@x.com:m1', 'ron@x.com', 'm1', 'ron@x.com:t1', 'a@b.com', 'ron@x.com',
                    '', 'Old mail', '2026-01-01 00:00:00', 's', 'body', '<id@mail>',
                    '', 'INBOX', 1, 0)
                """)
        }
        try AppDatabase.migrator.migrate(q)
        let message = try q.read { db in try Message.fetchOne(db, key: "ron@x.com:m1") }
        XCTAssertNotNil(message)
        XCTAssertEqual(message?.bccHeader, "")
        XCTAssertEqual(message?.subject, "Old mail")

        // v29: pre-existing rows carry no Authentication-Results verdict
        // (NULL = unjudged, VIP auto-load keeps prior behavior), and the new
        // column round-trips through the model.
        XCTAssertNil(message?.senderAuth)
        // v37: pre-existing rows have not recorded List-Unsubscribe (NULL).
        XCTAssertNil(message?.listUnsubscribe)
        XCTAssertNil(message?.listUnsubscribePost)
        // v43: pre-existing rows have not recorded Reply-To (NULL), and the
        // new column round-trips through the model.
        XCTAssertNil(message?.replyToHeader)
        // v47: pre-existing rows have not recorded Delivered-To (NULL).
        XCTAssertNil(message?.deliveredTo)
        if var message {
            message.replyToHeader = "Desk <desk@help.example>"
            try q.write { db in try message.save(db) }
            let reloaded = try q.read { db in try Message.fetchOne(db, key: "ron@x.com:m1") }
            XCTAssertEqual(reloaded?.replyToHeader, "Desk <desk@help.example>")
        }
        if var message {
            message.senderAuth = false
            try q.write { db in try message.save(db) }
            let reloaded = try q.read { db in try Message.fetchOne(db, key: "ron@x.com:m1") }
            XCTAssertEqual(reloaded?.senderAuth, false)
        }
    }

    /// A label created before v10 survives the upgrade and gains the color
    /// (nil) and sortOrder (unsorted) columns with their defaults; new values
    /// round-trip through LabelRow.
    func testUpgradeFromV9AddsLabelColorAndOrder() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v9")
        try q.write { db in
            try db.execute(sql: "INSERT INTO account (id, displayName, senderName) VALUES ('ron@x.com', 'Personal', '')")
            try db.execute(sql: """
                INSERT INTO label (id, accountId, gmailLabelId, name, type)
                VALUES ('ron@x.com:Label_1', 'ron@x.com', 'Label_1', 'Work', 'user')
                """)
        }
        try AppDatabase.migrator.migrate(q)
        let cols = try q.read { try $0.columns(in: "label").map(\.name) }
        XCTAssertTrue(cols.contains("color"), "v10 must add color")
        XCTAssertTrue(cols.contains("sortOrder"), "v10 must add sortOrder")

        var label = try XCTUnwrap(try q.read { try LabelRow.fetchOne($0, key: "ron@x.com:Label_1") })
        XCTAssertNil(label.color)
        XCTAssertEqual(label.sortOrder, LabelRow.unsorted)

        label.color = "#EB5757"
        label.sortOrder = 0
        try q.write { db in try label.save(db) }
        let reloaded = try q.read { try LabelRow.fetchOne($0, key: "ron@x.com:Label_1") }
        XCTAssertEqual(reloaded?.color, "#EB5757")
        XCTAssertEqual(reloaded?.sortOrder, 0)
    }

    /// A database created before v5 (real upgrade path) gains the
    /// scheduledSend table without touching existing rows.
    func testUpgradeFromV4AddsScheduledSends() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v4")
        try q.write { db in
            try db.execute(sql: "INSERT INTO account (id, displayName, senderName) VALUES ('ron@x.com', 'Personal', '')")
            XCTAssertFalse(try db.tableExists("scheduledSend"))
        }
        try AppDatabase.migrator.migrate(q)
        try q.read { db in
            XCTAssertTrue(try db.tableExists("scheduledSend"))
            XCTAssertEqual(try Account.fetchCount(db), 1)
        }
    }

    /// Scheduled sends round-trip, including their JSON-packed attachments.
    func testScheduledSendRoundTrip() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)
        let attachments = [MIMEBuilder.Attachment(filename: "a.pdf", mimeType: "application/pdf",
                                                  data: Data([1, 2, 3]))]
        let row = ScheduledSend(
            id: nil, accountId: "ron@x.com", toHeader: "jane@y.com",
            ccHeader: "", bccHeader: "", subject: "Later", body: "see you monday",
            sendAt: Date(timeIntervalSince1970: 1_800_000_000),
            replyToMessageId: nil, forward: false, replacingDraftId: "ron@x.com:d1",
            attachmentsJSON: ScheduledSend.encodeAttachments(attachments),
            createdAt: Date(timeIntervalSince1970: 1_751_500_000),
            messageId: "<fixed@mishmail.local>")
        try q.write { db in try row.insert(db) }

        let fetched = try q.read { db in try ScheduledSend.fetchOne(db) }
        XCTAssertNotNil(fetched?.id)
        XCTAssertEqual(fetched?.subject, "Later")
        XCTAssertEqual(fetched?.replacingDraftId, "ron@x.com:d1")
        XCTAssertEqual(fetched?.attachments.count, 1)
        XCTAssertEqual(fetched?.attachments.first?.filename, "a.pdf")
        XCTAssertEqual(fetched?.attachments.first?.data, Data([1, 2, 3]))
        XCTAssertEqual(fetched?.messageId, "<fixed@mishmail.local>")
    }

    /// Records round-trip through the schema (catches record/column drift).
    func testRecordRoundTrip() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)

        let account = Account(id: "ron@x.com", displayName: "Personal",
                              historyId: "123", lastSyncAt: Date(), senderName: "Ron Boger")
        let message = Message(
            id: "ron@x.com:m1", accountId: "ron@x.com", gmailId: "m1",
            threadId: "ron@x.com:t1", fromHeader: "Jane <jane@y.com>",
            toHeader: "ron@x.com", ccHeader: "cc@y.com", bccHeader: "bcc@z.com",
            subject: "Subject", date: Date(timeIntervalSince1970: 1_751_500_000),
            snippet: "snip", bodyText: "body text", bodyHTML: "<p>html</p>",
            messageIdHeader: "<id@mail>", referencesHeader: "<ref@mail>",
            labelIds: "INBOX UNREAD", isUnread: true, hasAttachment: false)

        try q.write { db in
            try account.save(db)
            try message.save(db)
        }
        let fetched = try q.read { db in try Message.fetchOne(db, key: "ron@x.com:m1") }
        XCTAssertEqual(fetched, message)
    }

    /// The FTS index is kept in sync by triggers and finds message bodies.
    func testFullTextSearchStaysInSync() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)
        try q.write { db in
            try Account(id: "ron@x.com", displayName: "P", historyId: nil,
                        lastSyncAt: nil, senderName: "").save(db)
            try Message(
                id: "ron@x.com:m1", accountId: "ron@x.com", gmailId: "m1",
                threadId: "ron@x.com:t1", fromHeader: "jane@y.com", toHeader: "",
                ccHeader: "", bccHeader: "", subject: "Zebra migration plans",
                date: Date(), snippet: "", bodyText: "the quick brown fox",
                bodyHTML: nil, messageIdHeader: "", referencesHeader: "",
                labelIds: "", isUnread: false, hasAttachment: false).save(db)
        }
        let hits = try q.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'zebra'") ?? 0
        }
        XCTAssertEqual(hits, 1)

        // Deleting the row removes it from the index.
        _ = try q.write { db in try Message.deleteOne(db, key: "ron@x.com:m1") }
        let after = try q.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'zebra'") ?? 0
        }
        XCTAssertEqual(after, 0)
    }

    /// Label-only message updates must not rebuild the external-content FTS
    /// row; indexed-column updates still replace the searchable text.
    func testFTSUpdateTriggerIgnoresLabelOnlyChanges() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)
        try q.write { db in
            try Account(id: "ron@x.com", displayName: "P", historyId: nil,
                        lastSyncAt: nil, senderName: "").save(db)
            try Message(
                id: "ron@x.com:m1", accountId: "ron@x.com", gmailId: "m1",
                threadId: "ron@x.com:t1", fromHeader: "jane@y.com", toHeader: "",
                ccHeader: "", bccHeader: "", subject: "Original subject",
                date: Date(), snippet: "", bodyText: "", bodyHTML: nil,
                messageIdHeader: "", referencesHeader: "", labelIds: "INBOX",
                isUnread: false, hasAttachment: false).save(db)
            try db.execute(sql: "UPDATE message SET labelIds = 'TRASH' WHERE id = ?",
                           arguments: ["ron@x.com:m1"])
        }
        try q.read { db in
            let oldHit = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'original'") ?? 0
            XCTAssertEqual(oldHit, 1)
        }
        try q.write { db in
            try db.execute(sql: "UPDATE message SET subject = 'Replacement subject' WHERE id = ?",
                           arguments: ["ron@x.com:m1"])
        }
        try q.read { db in
            let oldHit = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'original'") ?? 0
            let newHit = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'replacement'") ?? 0
            XCTAssertEqual(oldHit, 0)
            XCTAssertEqual(newHit, 1)
        }
    }

    /// Deleting an account cascades to its threads, messages and attachments.
    func testAccountDeleteCascades() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)
        try q.write { db in
            try Account(id: "ron@x.com", displayName: "P", historyId: nil,
                        lastSyncAt: nil, senderName: "").save(db)
            try Message(
                id: "ron@x.com:m1", accountId: "ron@x.com", gmailId: "m1",
                threadId: "ron@x.com:t1", fromHeader: "", toHeader: "",
                ccHeader: "", bccHeader: "", subject: "", date: Date(),
                snippet: "", bodyText: "", bodyHTML: nil, messageIdHeader: "",
                referencesHeader: "", labelIds: "", isUnread: false,
                hasAttachment: true).save(db)
            let att = AttachmentRow(id: nil, messageId: "ron@x.com:m1",
                                    gmailAttachmentId: "a1", filename: "f.pdf",
                                    mimeType: "application/pdf", size: 1)
            try att.insert(db)
            _ = try Account.deleteOne(db, key: "ron@x.com")
        }
        try q.read { db in
            XCTAssertEqual(try Message.fetchCount(db), 0)
            XCTAssertEqual(try AttachmentRow.fetchCount(db), 0)
        }
    }

    /// v15 rebuilds message_fts with prefix indexes. A message indexed before
    /// the upgrade must survive: the rebuilt index repopulates from it (so
    /// pre-v15 mail is still searchable), prefix queries match, and the sync
    /// triggers keep working after the rebuild.
    func testUpgradeToV15AddsFTSPrefixIndexes() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v14")
        try q.write { db in
            try db.execute(sql: "INSERT INTO account (id, displayName, senderName) VALUES ('ron@x.com', 'P', '')")
            try db.execute(sql: """
                INSERT INTO message (id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, bccHeader, subject, date, snippet, bodyText, messageIdHeader,
                    referencesHeader, labelIds, isUnread, hasAttachment)
                VALUES ('ron@x.com:m1', 'ron@x.com', 'm1', 'ron@x.com:t1', 'jane@y.com', '',
                    '', '', 'Zebra migration plans', '2026-01-01 00:00:00', '', 'the quick brown fox',
                    '<id@mail>', '', 'INBOX', 1, 0)
                """)
        }
        try AppDatabase.migrator.migrate(q, upTo: "v15")

        // The rebuilt FTS table declares prefix indexes.
        let sql = try q.read { db in
            try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'message_fts'") ?? ""
        }
        XCTAssertTrue(sql.lowercased().contains("prefix"),
                      "v15 must declare FTS prefix indexes; got: \(sql)")

        try q.read { db in
            // The pre-v15 row was repopulated into the rebuilt index …
            let full = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'zebra'") ?? 0
            XCTAssertEqual(full, 1, "existing rows must repopulate the rebuilt index")
            // … and a prefix query matches it.
            let prefix = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'mig*'") ?? 0
            XCTAssertEqual(prefix, 1, "prefix query must match")
        }

        // The sync triggers survive the rebuild: deleting the row clears it.
        _ = try q.write { db in try Message.deleteOne(db, key: "ron@x.com:m1") }
        let after = try q.read { db in
            try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'zebra'") ?? 0
        }
        XCTAssertEqual(after, 0, "sync triggers must survive the FTS rebuild")
    }

    /// v16 adds denormalized label flags + fromEmail on thread, backfilled
    /// from existing labelIds / newest message From.
    func testUpgradeToV16AddsLabelDenormColumns() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v15")
        try q.write { db in
            try db.execute(sql: "INSERT INTO account (id, displayName, senderName) VALUES ('ron@x.com', 'P', '')")
            try db.execute(sql: """
                INSERT INTO thread (id, accountId, gmailThreadId, subject, snippet, fromDisplay,
                    lastDate, isUnread, isStarred, inInbox, inTrash, labelIds, participants,
                    messageCount, hasAttachment)
                VALUES
                ('ron@x.com:t1', 'ron@x.com', 't1', 's', 'sn', 'Jane',
                 '2026-01-02 00:00:00', 0, 0, 1, 0, 'INBOX SENT CATEGORY_PROMOTIONS', 'Jane', 1, 0),
                ('ron@x.com:t2', 'ron@x.com', 't2', 'd', 'sn', 'Me',
                 '2026-01-02 00:00:00', 0, 0, 0, 0, 'DRAFT CATEGORY_SOCIAL', 'me', 1, 0)
                """)
            try db.execute(sql: """
                INSERT INTO message (id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, bccHeader, subject, date, snippet, bodyText, messageIdHeader,
                    referencesHeader, labelIds, isUnread, hasAttachment)
                VALUES
                ('ron@x.com:m1', 'ron@x.com', 'm1', 'ron@x.com:t1', 'Old <old@y.com>', '',
                 '', '', 's', '2026-01-01 00:00:00', '', '', '', '', 'INBOX', 0, 0),
                ('ron@x.com:m2', 'ron@x.com', 'm2', 'ron@x.com:t1', 'Jane Doe <Jane@Y.com>', '',
                 '', '', 's', '2026-01-02 00:00:00', '', '', '', '',
                 'INBOX SENT CATEGORY_PROMOTIONS', 0, 0),
                ('ron@x.com:m3', 'ron@x.com', 'm3', 'ron@x.com:t2', 'bare@z.com', '',
                 '', '', 'd', '2026-01-02 00:00:00', '', '', '', '',
                 'DRAFT CATEGORY_SOCIAL', 0, 0)
                """)
        }
        try AppDatabase.migrator.migrate(q)  // through latest (incl. v27 tab recompute)

        let cols = try q.read { try $0.columns(in: "thread").map(\.name) }
        for name in ["inSent", "inDrafts", "inPromotions", "inSocial", "fromEmail"] {
            XCTAssertTrue(cols.contains(name), "v16 must add \(name)")
        }

        let (t1, t2) = try q.read { db in
            (try MailThread.fetchOne(db, key: "ron@x.com:t1"),
             try MailThread.fetchOne(db, key: "ron@x.com:t2"))
        }
        XCTAssertEqual(t1?.inSent, true)
        XCTAssertEqual(t1?.inDrafts, false)
        // v27: tab flags from newest INBOX-bearing message labels.
        XCTAssertEqual(t1?.inPromotions, true)
        XCTAssertEqual(t1?.inSocial, false)
        XCTAssertEqual(t1?.fromEmail, "jane@y.com", "newest message From, lowercased")

        XCTAssertEqual(t2?.inSent, false)
        XCTAssertEqual(t2?.inDrafts, true)
        XCTAssertEqual(t2?.inPromotions, false)
        XCTAssertEqual(t2?.inSocial, true)
        XCTAssertEqual(t2?.fromEmail, "bare@z.com")
    }

    /// v27 recomputes Promotions/Social tab placement from the newest
    /// INBOX-bearing message so personal replies leave Primary.
    func testUpgradeToV27RecomputesTabCategoriesFromInboxBearing() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v26")
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, displayName, senderName)
                VALUES ('ron@x.com', 'P', '')
                """)
            // Stale denorm: union-style inPromotions=1 while the live reply is Primary.
            try db.execute(sql: """
                INSERT INTO thread (id, accountId, gmailThreadId, subject, snippet, fromDisplay,
                    lastDate, isUnread, isStarred, inInbox, inTrash, labelIds, participants,
                    messageCount, hasAttachment, inSent, inDrafts, inPromotions, inSocial, fromEmail)
                VALUES (
                    'ron@x.com:t1', 'ron@x.com', 't1', 'Windsurf invite', 'new link', 'Ryan',
                    '2026-07-22 00:00:00', 1, 0, 1, 0,
                    'CATEGORY_PERSONAL CATEGORY_PROMOTIONS IMPORTANT INBOX SENT',
                    'Ryan', 2, 0, 1, 0, 1, 0, 'ryan@cognition.ai')
                """)
            try db.execute(sql: """
                INSERT INTO message (id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, bccHeader, subject, date, snippet, bodyText, messageIdHeader,
                    referencesHeader, labelIds, isUnread, hasAttachment)
                VALUES
                ('ron@x.com:invite', 'ron@x.com', 'invite', 'ron@x.com:t1',
                 'Windsurf <no-reply@windsurf.com>', '', '', '', 'Windsurf invite',
                 '2026-07-19 00:00:00', '', '', '', '', 'CATEGORY_PROMOTIONS', 0, 0),
                ('ron@x.com:reply', 'ron@x.com', 'reply', 'ron@x.com:t1',
                 'Ryan <ryan@cognition.ai>', '', '', '', 'Windsurf invite',
                 '2026-07-22 00:00:00', '', '', '', '',
                 'IMPORTANT CATEGORY_PERSONAL INBOX', 1, 0)
                """)
        }
        try AppDatabase.migrator.migrate(q)

        let t = try q.read { db in try MailThread.fetchOne(db, key: "ron@x.com:t1") }
        XCTAssertEqual(t?.inInbox, true)
        XCTAssertEqual(t?.inPromotions, false,
                       "v27 must clear Promotions when newest INBOX message is personal")
        XCTAssertEqual(t?.inSocial, false)
    }

    /// v30 clears inTrash pinned by discarded DRAFT+TRASH while INBOX is live
    /// (Fund Expense / Anna case: inbox filter requires !inTrash).
    func testUpgradeToV30HealsInTrashPinnedByDiscardedDrafts() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v29")
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, displayName, senderName)
                VALUES ('ron@x.com', 'P', '')
                """)
            // Stale denorm: inTrash=1 from union of DRAFT+TRASH discarded drafts.
            try db.execute(sql: """
                INSERT INTO thread (id, accountId, gmailThreadId, subject, snippet, fromDisplay,
                    lastDate, isUnread, isStarred, inInbox, inTrash, labelIds, participants,
                    messageCount, hasAttachment, inSent, inDrafts, inPromotions, inSocial, fromEmail)
                VALUES (
                    'ron@x.com:fund', 'ron@x.com', 'fund', 'Fund Expense', 'LP note', 'Anna',
                    '2026-07-30 12:40:52', 1, 0, 1, 1,
                    'CATEGORY_PERSONAL DRAFT IMPORTANT INBOX SENT TRASH UNREAD',
                    'me .. Anna', 4, 1, 1, 1, 0, 0, 'anna@x.com')
                """)
            try db.execute(sql: """
                INSERT INTO message (id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, bccHeader, subject, date, snippet, bodyText, messageIdHeader,
                    referencesHeader, labelIds, isUnread, hasAttachment)
                VALUES
                ('ron@x.com:sent', 'ron@x.com', 'sent', 'ron@x.com:fund',
                 'ron@x.com', '', '', '', 'Fund Expense',
                 '2026-07-23 00:00:00', '', '', '', '', 'SENT', 0, 0),
                ('ron@x.com:d1', 'ron@x.com', 'd1', 'ron@x.com:fund',
                 'ron@x.com', '', '', '', 'Fund Expense',
                 '2026-07-23 01:00:00', '', '', '', '', 'DRAFT TRASH', 0, 1),
                ('ron@x.com:d2', 'ron@x.com', 'd2', 'ron@x.com:fund',
                 'ron@x.com', '', '', '', 'Fund Expense',
                 '2026-07-23 02:00:00', '', '', '', '', 'DRAFT TRASH', 0, 1),
                ('ron@x.com:reply', 'ron@x.com', 'reply', 'ron@x.com:fund',
                 'Anna <anna@x.com>', '', '', '', 'Fund Expense',
                 '2026-07-30 12:40:52', '', '', '', '',
                 'UNREAD IMPORTANT CATEGORY_PERSONAL INBOX', 1, 1)
                """)
        }
        try AppDatabase.migrator.migrate(q)

        let t = try q.read { db in try MailThread.fetchOne(db, key: "ron@x.com:fund") }
        XCTAssertEqual(t?.inInbox, true)
        XCTAssertEqual(t?.inTrash, false,
                       "v30 must clear inTrash when only discarded drafts are trashed")
        XCTAssertEqual(t?.inDrafts, false,
                       "v30 must clear inDrafts when only discarded drafts exist")
    }

    /// v45 rewrites the sender denorm for cached threads whose From header
    /// carried a decoy address in a quoted display name, and leaves normal
    /// threads untouched.
    func testUpgradeToV45RecomputesSpoofedSenderDenorm() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v42")
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, displayName, senderName)
                VALUES ('ron@x.com', 'P', '')
                """)
            // Stale denorm as the old first-pair parser derived it.
            try db.execute(sql: """
                INSERT INTO thread (id, accountId, gmailThreadId, subject, snippet, fromDisplay,
                    lastDate, isUnread, isStarred, inInbox, inTrash, labelIds, participants,
                    messageCount, hasAttachment, inSent, inDrafts, inPromotions, inSocial,
                    fromEmail, allFromEmails)
                VALUES
                ('ron@x.com:spoof', 'ron@x.com', 'spoof', 'Wire', '', 'Boss',
                 '2026-07-30 12:00:00', 1, 0, 1, 0, 'INBOX', 'Boss .. me', 2, 0, 1, 0, 0, 0,
                 'boss@trusted.com', 'boss@trusted.com ron@x.com'),
                ('ron@x.com:plain', 'ron@x.com', 'plain', 'Hi', '', 'Stale Name',
                 '2026-07-30 12:00:00', 0, 0, 1, 0, 'INBOX', 'Anna', 1, 0, 0, 0, 0, 0,
                 'anna@x.com', 'anna@x.com')
                """)
            try db.execute(sql: """
                INSERT INTO message (id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, bccHeader, subject, date, snippet, bodyText, messageIdHeader,
                    referencesHeader, labelIds, isUnread, hasAttachment)
                VALUES
                ('ron@x.com:s1', 'ron@x.com', 's1', 'ron@x.com:spoof',
                 'Ron <ron@x.com>', '', '', '', 'Wire',
                 '2026-07-29 00:00:00', '', '', '', '', 'SENT', 0, 0),
                ('ron@x.com:s2', 'ron@x.com', 's2', 'ron@x.com:spoof',
                 '"Boss <boss@trusted.com>" <Attacker@Evil.example>', '', '', '', 'Wire',
                 '2026-07-30 12:00:00', '', '', '', '', 'INBOX UNREAD', 1, 0),
                ('ron@x.com:p1', 'ron@x.com', 'p1', 'ron@x.com:plain',
                 'Anna <anna@x.com>', '', '', '', 'Hi',
                 '2026-07-30 12:00:00', '', '', '', '', 'INBOX', 0, 0)
                """)
        }
        try AppDatabase.migrator.migrate(q)

        let spoof = try q.read { db in try MailThread.fetchOne(db, key: "ron@x.com:spoof") }
        XCTAssertEqual(spoof?.fromEmail, "attacker@evil.example")
        XCTAssertEqual(spoof?.allFromEmails, "attacker@evil.example ron@x.com")
        XCTAssertEqual(spoof?.fromDisplay, "Boss <boss@trusted.com>")
        // Not a candidate header: the row is not rewritten at all.
        let plain = try q.read { db in try MailThread.fetchOne(db, key: "ron@x.com:plain") }
        XCTAssertEqual(plain?.fromEmail, "anna@x.com")
        XCTAssertEqual(plain?.fromDisplay, "Stale Name")
    }

    /// v30 must not clear inTrash on thread rows with zero cached messages
    /// (orphan / mid-prune). trashDraftFlags([]) is (false, false).
    func testUpgradeToV30SkipsThreadsWithNoMessages() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v29")
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, displayName, senderName)
                VALUES ('ron@x.com', 'P', '')
                """)
            try db.execute(sql: """
                INSERT INTO thread (id, accountId, gmailThreadId, subject, snippet, fromDisplay,
                    lastDate, isUnread, isStarred, inInbox, inTrash, labelIds, participants,
                    messageCount, hasAttachment, inSent, inDrafts, inPromotions, inSocial, fromEmail)
                VALUES (
                    'ron@x.com:orphan', 'ron@x.com', 'orphan', 'Gone', '', 'X',
                    '2026-07-01 00:00:00', 0, 0, 0, 1,
                    'TRASH', 'X', 0, 0, 0, 0, 0, 0, 'x@y.com')
                """)
        }
        try AppDatabase.migrator.migrate(q)
        let t = try q.read { db in try MailThread.fetchOne(db, key: "ron@x.com:orphan") }
        XCTAssertEqual(t?.inTrash, true,
                       "v30 must not clear inTrash when no message rows exist")
    }

    /// v17 rebuilds message_fts without bodyText (subject + fromHeader only).
    func testUpgradeToV17TrimsFTSBodyText() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v16")
        try q.write { db in
            try db.execute(sql: "INSERT INTO account (id, displayName, senderName) VALUES ('ron@x.com', 'P', '')")
            try db.execute(sql: """
                INSERT INTO message (id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, bccHeader, subject, date, snippet, bodyText, messageIdHeader,
                    referencesHeader, labelIds, isUnread, hasAttachment)
                VALUES ('ron@x.com:m1', 'ron@x.com', 'm1', 'ron@x.com:t1', 'jane@y.com', '',
                    '', '', 'Zebra migration plans', '2026-01-01 00:00:00', '', 'the quick brown fox',
                    '<id@mail>', '', 'INBOX', 1, 0)
                """)
        }
        try AppDatabase.migrator.migrate(q)

        let sql = try q.read { db in
            try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'message_fts'") ?? ""
        }
        let lower = sql.lowercased()
        XCTAssertTrue(lower.contains("subject"), "v17 FTS must index subject; got: \(sql)")
        XCTAssertTrue(lower.contains("fromheader") || lower.contains("fromHeader".lowercased()),
                      "v17 FTS must index fromHeader; got: \(sql)")
        XCTAssertFalse(lower.contains("bodytext"),
                       "v17 FTS must not index bodyText; got: \(sql)")
        XCTAssertTrue(lower.contains("prefix"), "v17 must keep prefix indexes; got: \(sql)")

        try q.read { db in
            // Subject still searchable…
            let subj = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'zebra'") ?? 0
            XCTAssertEqual(subj, 1)
            // …but body text is not in the index.
            let body = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'quick'") ?? 0
            XCTAssertEqual(body, 0, "body terms must not be indexed after v17")
        }
    }

    /// v18 adds composite indexes for hot mailbox list filters (including
    /// lastDate so ORDER BY need not sort all matching rows).
    /// Applies cleanly on a pre-seeded DB and leaves existing rows intact.
    func testUpgradeToV18AddsCompositeThreadIndexes() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v17")
        try q.write { db in
            try db.execute(sql: "INSERT INTO account (id, displayName, senderName) VALUES ('ron@x.com', 'P', '')")
            try db.execute(sql: """
                INSERT INTO thread (id, accountId, gmailThreadId, subject, snippet, fromDisplay,
                    lastDate, isUnread, isStarred, inInbox, inTrash, labelIds, participants,
                    messageCount, hasAttachment, inSent, inDrafts, inPromotions, inSocial, fromEmail)
                VALUES
                ('ron@x.com:t1', 'ron@x.com', 't1', 's', 'sn', 'Jane',
                 '2026-01-02 00:00:00', 1, 0, 1, 0, 'INBOX', 'Jane', 1, 0, 0, 0, 0, 0, 'jane@y.com')
                """)
        }
        try AppDatabase.migrator.migrate(q)

        let indexNames = try q.read { db in
            try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'index' AND tbl_name = 'thread' AND name LIKE 'thread_on_%'
                ORDER BY name
                """)
        }
        let expected = [
            "thread_on_accountId_lastDate",
            "thread_on_inDrafts_inTrash_lastDate",
            "thread_on_inInbox_inTrash_lastDate",
            "thread_on_inPromotions_inTrash_lastDate",
            "thread_on_inSent_inTrash_lastDate",
            "thread_on_inSocial_inTrash_lastDate",
            "thread_on_isStarred_inTrash_lastDate",
        ]
        for name in expected {
            XCTAssertTrue(indexNames.contains(name), "missing index \(name); got \(indexNames)")
        }

        // Pre-seeded row survives the index-only migration.
        let thread = try q.read { try MailThread.fetchOne($0, key: "ron@x.com:t1") }
        XCTAssertEqual(thread?.fromEmail, "jane@y.com")
        XCTAssertEqual(thread?.inInbox, true)
    }

    /// v19 adds inSpam and backfills from labelIds (exact token, not substring).
    func testUpgradeToV19AddsInSpamAndBackfills() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v18")
        try q.write { db in
            try db.execute(sql: "INSERT INTO account (id, displayName, senderName) VALUES ('ron@x.com', 'P', '')")
            try db.execute(sql: """
                INSERT INTO thread (id, accountId, gmailThreadId, subject, snippet, fromDisplay,
                    lastDate, isUnread, isStarred, inInbox, inTrash, labelIds, participants,
                    messageCount, hasAttachment, inSent, inDrafts, inPromotions, inSocial, fromEmail)
                VALUES
                ('ron@x.com:t1', 'ron@x.com', 't1', 's', 'sn', 'Spam',
                 '2026-01-02 00:00:00', 1, 0, 0, 0, 'SPAM CATEGORY_PROMOTIONS', 'Spam', 1, 0,
                 0, 0, 1, 0, 'spam@x.com'),
                ('ron@x.com:t2', 'ron@x.com', 't2', 's', 'sn', 'Ok',
                 '2026-01-02 00:00:00', 1, 0, 1, 0, 'INBOX CATEGORY_PROMOTIONS', 'Ok', 1, 0,
                 0, 0, 1, 0, 'ok@x.com'),
                ('ron@x.com:t3', 'ron@x.com', 't3', 's', 'sn', 'Only',
                 '2026-01-02 00:00:00', 0, 0, 0, 0, 'SPAM', 'Only', 1, 0,
                 0, 0, 0, 0, 'only@x.com')
                """)
            // Messages so v27 tab recompute has a source for CATEGORY_PROMOTIONS.
            try db.execute(sql: """
                INSERT INTO message (id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, bccHeader, subject, date, snippet, bodyText, messageIdHeader,
                    referencesHeader, labelIds, isUnread, hasAttachment)
                VALUES
                ('ron@x.com:m1', 'ron@x.com', 'm1', 'ron@x.com:t1', 'spam@x.com', '',
                 '', '', 's', '2026-01-02 00:00:00', '', '', '', '',
                 'SPAM CATEGORY_PROMOTIONS', 1, 0),
                ('ron@x.com:m2', 'ron@x.com', 'm2', 'ron@x.com:t2', 'ok@x.com', '',
                 '', '', 's', '2026-01-02 00:00:00', '', '', '', '',
                 'INBOX CATEGORY_PROMOTIONS', 1, 0),
                ('ron@x.com:m3', 'ron@x.com', 'm3', 'ron@x.com:t3', 'only@x.com', '',
                 '', '', 's', '2026-01-02 00:00:00', '', '', '', '',
                 'SPAM', 0, 0)
                """)
        }
        try AppDatabase.migrator.migrate(q)

        let cols = try q.read { try $0.columns(in: "thread").map(\.name) }
        XCTAssertTrue(cols.contains("inSpam"), "v19 must add inSpam")

        let (t1, t2, t3) = try q.read { db in
            (try MailThread.fetchOne(db, key: "ron@x.com:t1"),
             try MailThread.fetchOne(db, key: "ron@x.com:t2"),
             try MailThread.fetchOne(db, key: "ron@x.com:t3"))
        }
        XCTAssertEqual(t1?.inSpam, true)
        XCTAssertEqual(t1?.inPromotions, true)
        XCTAssertEqual(t2?.inSpam, false)
        XCTAssertEqual(t3?.inSpam, true)
    }

    /// v33 rebuilds message_fts with toHeader + ccHeader so sent-without-reply
    /// threads are searchable by recipient. Vocab must be dropped first and
    /// recreated after the new FTS table (v31 WARNING).
    func testUpgradeToV33IndexesRecipientHeadersAndKeepsVocab() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v32")
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, displayName, senderName)
                VALUES ('me@x.com', 'Me', '')
                """)
            try db.execute(sql: """
                INSERT INTO thread (
                    id, accountId, gmailThreadId, subject, snippet, fromDisplay,
                    lastDate, isUnread, isStarred, inInbox, inTrash, labelIds,
                    participants, messageCount, hasAttachment,
                    inSent, inDrafts, inPromotions, inSocial, fromEmail,
                    inSpam, allFromEmails)
                VALUES (
                    'me@x.com:sent1', 'me@x.com', 'sent1', 'surgery update', 'sn', 'Me',
                    '2026-01-02 00:00:00', 0, 0, 0, 0, 'SENT',
                    'Claire', 1, 0,
                    1, 0, 0, 0, 'me@x.com',
                    0, 'me@x.com')
                """)
            // Recipient lives only in toHeader (sent-without-reply shape).
            try db.execute(sql: """
                INSERT INTO message (
                    id, accountId, gmailId, threadId, fromHeader, toHeader,
                    ccHeader, bccHeader, subject, date, snippet, bodyText,
                    messageIdHeader, referencesHeader, labelIds, isUnread,
                    hasAttachment)
                VALUES (
                    'me@x.com:m1', 'me@x.com', 'm1', 'me@x.com:sent1',
                    'Me <me@x.com>', 'Claire Ferrari <claire@ferrariortho.com>',
                    '', '', 'surgery update', '2026-01-02 00:00:00', 'sn', '',
                    '<id@mail>', '', 'SENT', 0, 0)
                """)
        }
        // Pre-v33: recipient terms are not in the FTS index.
        try q.read { db in
            let before = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'claire'") ?? 0
            XCTAssertEqual(before, 0,
                           "pre-v33 FTS must not index toHeader")
            XCTAssertTrue(try db.tableExists("message_fts_vocab"),
                          "v31 vocab must exist before v33 rebuild")
        }

        try AppDatabase.migrator.migrate(q)

        let ftsSQL = try q.read { db in
            try String.fetchOne(db, sql:
                "SELECT sql FROM sqlite_master WHERE name = 'message_fts'") ?? ""
        }
        let lower = ftsSQL.lowercased()
        for col in ["subject", "fromheader", "toheader", "ccheader"] {
            XCTAssertTrue(lower.contains(col),
                          "v33 FTS must index \(col); got: \(ftsSQL)")
        }
        XCTAssertFalse(lower.contains("bodytext"),
                       "v33 must still omit bodyText; got: \(ftsSQL)")
        XCTAssertTrue(lower.contains("prefix"),
                      "v33 must keep prefix indexes; got: \(ftsSQL)")

        try q.read { db in
            XCTAssertTrue(try db.tableExists("message_fts_vocab"),
                          "v33 must recreate message_fts_vocab")
            let byTo = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'claire'") ?? 0
            XCTAssertEqual(byTo, 1, "toHeader must be searchable after v33")
            let byDomain = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'ferrariortho'") ?? 0
            XCTAssertEqual(byDomain, 1, "address local-part domain must match")
            let bySubj = try Int.fetchOne(db, sql:
                "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'surgery'") ?? 0
            XCTAssertEqual(bySubj, 1, "subject must remain searchable")
            // Vocab is a live view — recipient tokens must appear after rebuild.
            let vocabHit = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM message_fts_vocab
                WHERE term = 'claire' OR term = 'ferrariortho'
                """) ?? 0
            XCTAssertGreaterThan(vocabHit, 0,
                                 "message_fts_vocab must reflect new FTS terms")
        }
    }
}
