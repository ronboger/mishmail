import XCTest
import GRDB

/// Send Now and Edit → Send must not deliver a message twice when an earlier
/// attempt may have reached Gmail.
final class ResendPolicyTests: XCTestCase {
    private let first = "<first@mishmail.local>"
    private let fresh = "<fresh@mishmail.local>"

    // MARK: What a failure proves

    func testUnclearFailureRecordsTheAttempt() {
        let errors: [Error] = [URLError(.timedOut), URLError(.networkConnectionLost),
                               GmailError.http(500, ""), GmailError.http(503, "")]
        for error in errors {
            XCTAssertEqual(ResendPolicy.attemptedId(afterFailure: error, messageId: first,
                                                    previous: ""), first, "\(error)")
        }
    }

    func testClearRefusalRecordsNothing() {
        for error: Error in [GmailError.http(400, "Invalid To header"), OAuthError.invalidGrant] {
            XCTAssertEqual(ResendPolicy.attemptedId(afterFailure: error, messageId: first,
                                                    previous: ""), "")
            // It does not erase what an older attempt left open either.
            XCTAssertEqual(ResendPolicy.attemptedId(afterFailure: error, messageId: fresh,
                                                    previous: first), first)
        }
    }

    // MARK: After the lookup

    func testFoundUnchangedCopyIsAlreadySent() {
        XCTAssertEqual(ResendPolicy.action(after: .found, messageId: first,
                                           attemptedMessageId: first), .alreadySent)
    }

    /// The old version arrived and the user changed the text since: neither
    /// drop the edit nor send a second version without asking.
    func testFoundCopyOfAnEditedMessageGoesBackToTheUser() {
        XCTAssertEqual(ResendPolicy.action(after: .found, messageId: fresh,
                                           attemptedMessageId: first), .returnEdited)
    }

    func testNotFoundDelivers() {
        XCTAssertEqual(ResendPolicy.action(after: .notFound, messageId: first,
                                           attemptedMessageId: first), .deliver)
    }

    func testFailedLookupWaitsInsteadOfSending() {
        func action(_ error: Error) -> ResendPolicy.Action {
            ResendPolicy.action(after: .failed(error), messageId: first, attemptedMessageId: first)
        }
        XCTAssertEqual(action(URLError(.notConnectedToInternet)), .wait(.stopSweep))
        XCTAssertEqual(action(GmailError.http(503, "")), .wait(.hold(.retry)))
        XCTAssertEqual(action(OAuthError.invalidGrant), .wait(.hold(.signIn)))
    }

    // MARK: Identity through compose

    func testUnchangedMessageKeepsItsIdAndAnEditedOneDoesNot() {
        XCTAssertEqual(ResendPolicy.messageId(restored: first, freshId: fresh,
                                              contentChanged: false), first)
        XCTAssertEqual(ResendPolicy.messageId(restored: first, freshId: fresh,
                                              contentChanged: true), fresh)
    }

    /// An edited message still looks for the version that was attempted.
    func testLookupUsesTheAttemptedId() {
        XCTAssertEqual(ResendPolicy.lookupId(messageId: fresh, attemptedMessageId: first), first)
        XCTAssertEqual(ResendPolicy.lookupId(messageId: fresh, attemptedMessageId: ""), fresh)
    }

    func testContentSeesEveryEditableField() {
        let base = ResendPolicy.Content(from: "a@x.com", to: "b@x.com", cc: "", bcc: "",
                                        subject: "S", body: "B", attachments: [])
        let edits: [(inout ResendPolicy.Content) -> Void] = [
            { $0.from = "c@x.com" }, { $0.to = "c@x.com" }, { $0.cc = "c@x.com" },
            { $0.bcc = "c@x.com" }, { $0.subject = "T" }, { $0.body = "C" },
            { $0.attachments = [.init(filename: "a", mimeType: "text/plain", data: Data())] },
        ]
        for edit in edits {
            var changed = base
            edit(&changed)
            XCTAssertNotEqual(changed, base)
        }
    }

    // MARK: Storage

    private func makeRow(messageId: String) -> ScheduledSend {
        ScheduledSend(
            id: nil, accountId: "a@x.com", toHeader: "b@x.com", ccHeader: "", bccHeader: "",
            subject: "S", body: "B", sendAt: Date(), replyToMessageId: nil, forward: false,
            replacingDraftId: nil, attachmentsJSON: ScheduledSend.encodeAttachments([]),
            createdAt: Date(), messageId: messageId)
    }

    /// The Scheduled list can hold a copy from before the sweep tried the row.
    func testTakeReturnsTheAttemptRecordedAfterTheCallersCopy() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q)
        try q.write { db in try makeRow(messageId: first).insert(db) }
        let stale = try XCTUnwrap(try q.read { db in try ScheduledSend.fetchOne(db) })
        XCTAssertEqual(stale.attemptedMessageId, "", "a new row was never attempted")
        let id = try XCTUnwrap(stale.id)
        try q.write { db in try ScheduledSend.markAttempted(db, id: id) }

        let taken = try q.write { db in try ScheduledSend.take(db, id: id) }
        XCTAssertEqual(taken?.attemptedMessageId, first)
        XCTAssertEqual(try q.read { db in try ScheduledSend.fetchCount(db) }, 0)
        XCTAssertNil(try q.write { db in try ScheduledSend.take(db, id: id) },
                     "a row is handed out once")
    }

    /// Rows from before v48 have no attempt record, so they are looked up.
    func testV48TreatsOldScheduledRowsAsAttempted() throws {
        let q = try DatabaseQueue()
        try AppDatabase.migrator.migrate(q, upTo: "v47")
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO scheduledSend (accountId, toHeader, ccHeader, bccHeader, subject, body,
                                           sendAt, forward, attachmentsJSON, createdAt, messageId)
                VALUES ('a@x.com', 'b@x.com', '', '', 'S', 'B', '2026-01-01 00:00:00.000', 0,
                        X'5B5D', '2026-01-01 00:00:00.000', '<old@mishmail.local>')
                """)
        }
        try AppDatabase.migrator.migrate(q)
        let row = try q.read { db in try ScheduledSend.fetchOne(db) }
        XCTAssertEqual(row?.attemptedMessageId, "<old@mishmail.local>")
    }
}
