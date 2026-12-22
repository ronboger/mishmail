import XCTest

/// Labels on a checked set. `l` with checked rows labeled only the focused
/// thread; the picker now works on the whole set, by label name.
final class LabelAssignmentTests: XCTestCase {
    private let a = "a@x.com", b = "b@y.com"

    private func thread(_ id: String, _ account: String, _ labels: String = "INBOX") -> MailThread {
        MailThread(
            id: "\(account):\(id)", accountId: account, gmailThreadId: id,
            subject: id, snippet: "", fromDisplay: "F", lastDate: Date(), isUnread: false,
            isStarred: false, inInbox: true, inTrash: false, labelIds: labels,
            snoozeUntil: nil, participants: "F", messageCount: 1, hasAttachment: false,
            reminderAt: nil)
    }

    private func label(_ name: String, _ id: String, _ account: String) -> LabelRow {
        LabelRow(id: "\(account):\(id)", accountId: account, gmailLabelId: id,
                 name: name, type: "user", color: nil)
    }

    /// Label_1 is Work in one account and Travel in the other.
    private var labels: [String: [LabelRow]] {
        [a: [label("Work", "Label_1", a), label("Home", "Label_2", a)],
         b: [label("Travel", "Label_1", b), label("work", "Label_7", b)]]
    }

    private func choice(_ name: String, _ threads: [MailThread]) throws -> LabelAssignment.Choice {
        try XCTUnwrap(LabelAssignment.choices(for: threads, labelsByAccount: labels)
            .first { $0.name == name })
    }

    func testOneThreadListsItsAccountsLabels() {
        let rows = LabelAssignment.choices(
            for: [thread("1", a, "INBOX Label_1")], labelsByAccount: labels)
        XCTAssertEqual(rows.map(\.name), ["Work", "Home"])
        XCTAssertEqual(rows.map(\.state), [.all, .none])
    }

    func testAcrossAccountsOneRowPerName() throws {
        let threads = [thread("1", a), thread("2", b), thread("3", b)]
        let rows = LabelAssignment.choices(for: threads, labelsByAccount: labels)
        XCTAssertEqual(rows.map(\.name), ["Work", "Home", "Travel"])
        XCTAssertEqual(rows.map(\.eligible), [3, 1, 2])
        XCTAssertEqual(rows[0].labelIds, [a: "Label_1", b: "Label_7"])
    }

    /// Label_1 on a thread in B is Travel, not Work.
    func testStateReadsEachAccountsOwnId() throws {
        let threads = [thread("1", a, "Label_1"), thread("2", b, "Label_1")]
        XCTAssertEqual(try choice("Work", threads).state, .some)
        XCTAssertEqual(try choice("Travel", threads).state, .all)
        XCTAssertEqual(try choice("Home", threads).state, .none)
    }

    func testMixedAppliesToTheRestOnly() throws {
        let threads = [thread("1", a, "Label_1"), thread("2", a), thread("3", b)]
        let plan = LabelAssignment.plan(
            labelIds: try choice("Work", threads).labelIds, threads: threads)
        XCTAssertTrue(plan.applies)
        XCTAssertEqual(plan.groups.map(\.labelId), ["Label_1", "Label_7"])
        XCTAssertEqual(plan.groups.map { $0.threads.map(\.gmailThreadId) }, [["2"], ["3"]])
        XCTAssertTrue(plan.skipped.isEmpty)
        XCTAssertEqual(LabelAssignment.undoLabel(plan, name: "Work"),
                       "Labeled 2 conversations “Work”")
        XCTAssertNil(LabelAssignment.skippedNotice(plan, name: "Work"))
    }

    func testAllHaveItRemoves() throws {
        let threads = [thread("1", a, "Label_1"), thread("2", b, "Label_7")]
        let plan = LabelAssignment.plan(
            labelIds: try choice("Work", threads).labelIds, threads: threads)
        XCTAssertFalse(plan.applies)
        XCTAssertEqual(plan.groups.count, 2)
        XCTAssertEqual(LabelAssignment.undoLabel(plan, name: "Work"),
                       "Removed “Work” from 2 conversations")
    }

    func testThreadsOfAnAccountWithoutTheLabelAreSkippedAndReported() throws {
        let threads = [thread("1", a), thread("2", b), thread("3", b, "Label_2")]
        let plan = LabelAssignment.plan(
            labelIds: try choice("Home", threads).labelIds, threads: threads)
        XCTAssertEqual(plan.groups.map(\.accountId), [a])
        XCTAssertEqual(plan.skipped.map(\.gmailThreadId), ["2", "3"])
        XCTAssertEqual(LabelAssignment.undoLabel(plan, name: "Home"),
                       "Labeled 1 conversation “Home”")
        XCTAssertEqual(LabelAssignment.skippedNotice(plan, name: "Home"),
                       "Skipped 2 conversations: no “Home” label in b@y.com")
    }

    func testCreateNameNeedsANameNoTargetAccountHas() {
        func name(_ query: String, _ threads: [MailThread]) -> String? {
            LabelAssignment.createName(query: query, threads: threads, labelsByAccount: labels)
        }
        XCTAssertEqual(name(" Taxes ", [thread("1", a)]), "Taxes")
        XCTAssertEqual(name("travel", [thread("1", a)]), "travel")
        XCTAssertNil(name("travel", [thread("1", a), thread("2", b)]))
        XCTAssertNil(name("  ", [thread("1", a)]))
        XCTAssertNil(name("Taxes", []))
    }
}
