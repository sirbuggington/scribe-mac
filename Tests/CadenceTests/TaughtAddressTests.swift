import XCTest
@testable import FlowRuntime

final class TaughtAddressTests: XCTestCase {
    func testOnlyTaughtAddressSkipsSurnameAlignment() {
        let terms = CleanupV3ProtectedTerms(["jane.smyth@example.com"])
        let text = "Jane Smith uses jane.smyth@example.com"
        XCTAssertEqual(CleanupV3Post.finish(text, protectedTerms: terms), text)
        XCTAssertEqual(
            CleanupV3Post.finish(text + " and jane.smyth@example.org.", protectedTerms: terms),
            text + " and jane.smith@example.org."
        )
    }
}
