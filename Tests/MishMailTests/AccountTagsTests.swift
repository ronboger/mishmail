import XCTest

final class AccountTagsTests: XCTestCase {
    private func source(_ id: String, _ label: String = "", sender: String = "") -> AccountTags.Source {
        .init(id: id, displayName: label.isEmpty ? id : label, senderName: sender)
    }

    func testOneAccountHasNoTag() {
        XCTAssertEqual(AccountTags.titles(for: [source("a@x.com", "Work")]), [:])
    }

    func testUserLabelWinsOverAddress() {
        let tags = AccountTags.titles(for: [source("a@x.com", "Work"), source("b@y.org")])
        XCTAssertEqual(tags, ["a@x.com": "Work", "b@y.org": "y"])
    }

    func testGoogleProfileNameIsNotATag() {
        let tags = AccountTags.titles(for: [
            source("a@x.com", "Alex Rivera", sender: "Alex Rivera"),
            source("b@y.org", "Alex Rivera", sender: "Alex Rivera"),
        ])
        XCTAssertEqual(tags, ["a@x.com": "x", "b@y.org": "y"])
    }

    func testDomainNameSkipsSubdomainsAndRegistrySuffixes() {
        let tags = AccountTags.titles(for: [
            source("a@eecs.berkeley.edu"), source("a@ox.ac.uk"), source("a@berkeley.org")])
        XCTAssertEqual(tags, ["a@eecs.berkeley.edu": "eecs.berkeley.edu",
                              "a@ox.ac.uk": "ox", "a@berkeley.org": "berkeley.org"])
    }

    func testSharedDomainUsesTheLocalPartOnBoth() {
        let tags = AccountTags.titles(for: [
            source("one@gmail.com"), source("two@gmail.com"), source("one@z.edu")])
        XCTAssertEqual(tags, ["one@gmail.com": "one", "two@gmail.com": "two", "one@z.edu": "z"])
    }

    func testSameLabelTwiceFallsBackToAddresses() {
        let tags = AccountTags.titles(for: [source("a@x.com", "Mail"), source("b@y.org", "mail")])
        XCTAssertEqual(tags, ["a@x.com": "x", "b@y.org": "y"])
    }

    func testTagsAreAlwaysDistinct() {
        let tags = AccountTags.titles(for: [
            source("a@x.com"), source("b@x.com"), source("c@y.org", "a"), source("a@y.org")])
        XCTAssertEqual(tags.count, 4)
        XCTAssertEqual(Set(tags.values.map { $0.lowercased() }).count, 4)
    }
}
