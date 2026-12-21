import XCTest
@testable import DualtapCore

final class StagingTests: XCTestCase {
    func testFirstAttemptIsPlainTimestamp() {
        XCTAssertEqual(stagingDirName(timestamp: "20261221_101500", attempt: 0), "20261221_101500")
    }

    func testLaterAttemptsAreSuffixed() {
        XCTAssertEqual(stagingDirName(timestamp: "20261221_101500", attempt: 1), "20261221_101500_2")
        XCTAssertEqual(stagingDirName(timestamp: "20261221_101500", attempt: 2), "20261221_101500_3")
    }

    func testNamesAreDistinct() {
        let names = (0..<10).map { stagingDirName(timestamp: "t", attempt: $0) }
        XCTAssertEqual(Set(names).count, names.count)
    }
}
