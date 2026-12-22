import XCTest
import GRDB

/// Reopening a draft whose files do not download must never end in a save
/// that replaces the draft without them.
final class MissingAttachmentTests: XCTestCase {
    private func file(_ name: String) -> MIMEBuilder.Attachment {
        .init(filename: name, mimeType: "text/plain", data: Data(name.utf8))
    }

    private func makeDB(upTo version: String? = nil) throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        if let version {
            try AppDatabase.migrator.migrate(q, upTo: version)
        } else {
            try AppDatabase.migrator.migrate(q)
        }
        return q
    }

    // MARK: Upload gate

    func testSaveDoesNotGoToGmailWhileFilesAreMissing() {
        XCTAssertFalse(DraftSavePolicy.uploads(isOffline: false, missing: [.message("a:d1")]))
        XCTAssertFalse(DraftSavePolicy.uploads(isOffline: false, missing: [.file("a.pdf")]))
        XCTAssertFalse(DraftSavePolicy.uploads(isOffline: true, missing: []))
        XCTAssertTrue(DraftSavePolicy.uploads(isOffline: false, missing: []))
    }

    // MARK: Folding a download into the card

    func testFailedDownloadStaysMissing() {
        let result = MissingAttachment.applying(
            .init(loaded: [], error: URLError(.notConnectedToInternet)),
            missing: [.message("a:d1")], files: [])
        XCTAssertEqual(result.missing, [.message("a:d1")])
        XCTAssertTrue(result.files.isEmpty)
    }

    /// Forward all: one message's files load, another's do not.
    func testPartialDownloadKeepsOnlyTheFailedSourceMissing() {
        let result = MissingAttachment.applying(
            .init(loaded: [(.message("a:m1"), [file("one.txt")])], error: URLError(.timedOut)),
            missing: [.message("a:m1"), .message("a:m2")], files: [file("dropped.txt")])
        XCTAssertEqual(result.missing, [.message("a:m2")])
        XCTAssertEqual(result.files.map(\.filename), ["dropped.txt", "one.txt"])
    }

    func testRetryThatSucceedsClearsMissing() {
        let result = MissingAttachment.applying(
            .init(loaded: [(.message("a:d1"), [file("one.txt")])]),
            missing: [.message("a:d1")], files: [])
        XCTAssertTrue(DraftSavePolicy.uploads(isOffline: false, missing: result.missing))
        XCTAssertEqual(result.files.map(\.filename), ["one.txt"])
    }

    /// A save applies the pass that the card may already have applied.
    func testApplyingTheSamePassTwiceAddsNoDuplicateFiles() {
        let load = MissingAttachment.Load(loaded: [(.message("a:d1"), [file("one.txt")])])
        let once = MissingAttachment.applying(load, missing: [.message("a:d1")], files: [])
        let twice = MissingAttachment.applying(load, missing: once.missing, files: once.files)
        XCTAssertEqual(twice.files.count, 1)
    }

    /// The user removed the source: its late files do not come back.
    func testFilesOfARemovedSourceAreIgnored() {
        let load = MissingAttachment.Load(loaded: [(.message("a:d1"), [file("one.txt")])])
        let result = MissingAttachment.applying(load, missing: [], files: [])
        XCTAssertTrue(result.files.isEmpty)
    }

    // MARK: Storage

    func testUnreadableStorageCountsAsMissing() {
        XCTAssertFalse(MissingAttachment.decode(Data("nonsense".utf8)).isEmpty)
        XCTAssertTrue(MissingAttachment.decode(Data("[]".utf8)).isEmpty)
    }

    func testOutboxRowRemembersMissingFiles() throws {
        let q = try makeDB()
        let missing: [MissingAttachment] = [.message("a@x.com:d1"), .file("report.pdf")]
        var row = LocalDraft(
            id: nil, accountId: "a@x.com", fromEmail: "", toHeader: "b@x.com",
            ccHeader: "", bccHeader: "", subject: "S", body: "B",
            replyToMessageId: nil, forward: false, replacingDraftId: "a@x.com:d1",
            attachmentsJSON: ScheduledSend.encodeAttachments([]),
            createdAt: Date(), updatedAt: Date())
        row.missingAttachmentsJSON = MissingAttachment.encode(missing)
        try q.write { db in try row.insert(db) }
        let fetched = try XCTUnwrap(try q.read { db in try LocalDraft.fetchOne(db) })
        XCTAssertEqual(fetched.missingAttachments, missing)
        XCTAssertFalse(DraftSavePolicy.uploads(isOffline: false,
                                               missing: fetched.missingAttachments))
    }

    func testV48KeepsOldOutboxRowsUploadable() throws {
        let q = try makeDB(upTo: "v47")
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO localDraft (accountId, toHeader, ccHeader, bccHeader, subject, body,
                                        attachmentsJSON, createdAt, updatedAt)
                VALUES ('a@x.com', '', '', '', 'Old', 'B', X'5B5D',
                        '2026-01-01 00:00:00.000', '2026-01-01 00:00:00.000')
                """)
        }
        try AppDatabase.migrator.migrate(q)
        let fetched = try XCTUnwrap(try q.read { db in try LocalDraft.fetchOne(db) })
        XCTAssertEqual(fetched.subject, "Old")
        XCTAssertEqual(fetched.missingAttachments, [])
    }

    // MARK: Text

    func testChipLabel() {
        XCTAssertEqual(MissingAttachment.chipLabel([.message("a:d1")]), "Attachments not loaded")
        XCTAssertEqual(MissingAttachment.chipLabel([.file("a.pdf")]), "a.pdf not loaded")
        XCTAssertEqual(MissingAttachment.chipLabel([.file("a"), .file("b")]), "2 files not loaded")
        XCTAssertEqual(MissingAttachment.chipLabel([.file("a"), .message("m")]),
                       "Attachments not loaded")
    }

    // MARK: Outbox pass

    /// One signed-out account must not hold back the other accounts' drafts.
    func testSignedOutAccountDoesNotStopTheOutboxPass() {
        for error: Error in [OAuthError.invalidGrant, GmailError.noRefreshToken("a@x.com")] {
            XCTAssertEqual(LocalDraftFlush.disposition(after: error), .skipAccount)
        }
        XCTAssertEqual(LocalDraftFlush.disposition(after: URLError(.notConnectedToInternet)),
                       .stopPass)
        XCTAssertEqual(LocalDraftFlush.disposition(after: GmailError.http(400, "")), .keepRow)
    }
}
