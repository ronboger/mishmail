import XCTest

final class ErrorRecoveryTests: XCTestCase {
    func testReauthorizationPresentationCarriesItsRecoveryAction() {
        let error = ErrorRecovery.reauthorizationRequired(for: "person@example.org")

        XCTAssertEqual(error.recovery, .reauthorize)
        XCTAssertEqual(
            error.message,
            "person@example.org: is signed out. Sign in again to get new mail.")
    }

    func testRetryPresentationDoesNotInferRecoveryFromMessageWording() {
        let message = "person@example.org: needs to be reauthorized someday."
        let error = ErrorRecovery.retry(message, accountID: "work")
        XCTAssertEqual(error.accountID, "work")

        XCTAssertEqual(error.message, message)
        XCTAssertEqual(error.recovery, .retrySync)
    }
}
