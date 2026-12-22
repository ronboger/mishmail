import XCTest

/// "Search all of Gmail" results belong to the query that asked for them.
final class ServerSearchMatchesTests: XCTestCase {
    func testIdsCountOnlyForTheirQuery() {
        let m = ServerSearchMatches(query: "invoice", ids: ["a:1"])
        XCTAssertEqual(m.ids(for: "invoice"), ["a:1"])
        XCTAssertEqual(m.ids(for: "invoices"), [])
        XCTAssertEqual(m.ids(for: ""), [])
    }

    func testALateAnswerToAnOldQueryIsDropped() {
        XCTAssertNil(ServerSearchMatches.recording(
            ["a:1"], query: "invoice", search: "", current: nil))
        let current = ServerSearchMatches(query: "lunch", ids: ["a:2"])
        XCTAssertEqual(ServerSearchMatches.recording(
            ["a:1"], query: "invoice", search: "lunch", current: current), current)
    }

    func testRepeatRunsOfOneQueryAdd() {
        let first = ServerSearchMatches.recording(
            ["a:1", "a:2"], query: "q", search: "q", current: nil)
        let second = ServerSearchMatches.recording(
            ["a:2", "b:3"], query: "q", search: "q", current: first)
        XCTAssertEqual(second?.ids, ["a:1", "a:2", "b:3"])
        // Gmail found nothing: no state, so the local results stay.
        XCTAssertNil(ServerSearchMatches.recording([], query: "q", search: "q", current: nil))
        // A new query replaces the old one's ids.
        XCTAssertEqual(ServerSearchMatches.recording(
            ["a:9"], query: "r", search: "r", current: first)?.ids, ["a:9"])
    }
}
