import UserNotifications
import XCTest

final class NotificationClicksTests: XCTestCase {
    private let click = UNNotificationDefaultActionIdentifier

    func testClickLinksToTheConversationInItsAccount() throws {
        let info = NotificationClicks.userInfo(accountId: "a+b@x.com", gmailThreadId: "18c2f")
        let url = try XCTUnwrap(NotificationClicks.link(userInfo: info, actionIdentifier: click))
        XCTAssertEqual(MishMailDeepLinks.parseThreadURL(url),
                       .init(token: "18c2f", accountEmail: "a+b@x.com"))
    }

    func testDismissOpensNothing() {
        let info = NotificationClicks.userInfo(accountId: "a@x.com", gmailThreadId: "18c2f")
        XCTAssertNil(NotificationClicks.link(
            userInfo: info, actionIdentifier: UNNotificationDismissActionIdentifier))
    }

    func testNotificationWithoutAConversationOpensNothing() {
        XCTAssertNil(NotificationClicks.link(userInfo: [:], actionIdentifier: click))
    }

    func testOnlyThreadLinksAreOpened() {
        XCTAssertNil(NotificationClicks.link(
            userInfo: ["threadLink": "https://example.com/"], actionIdentifier: click))
    }
}
