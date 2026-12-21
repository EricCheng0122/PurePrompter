import XCTest
@testable import PurePrompter

final class SmokeTests: XCTestCase {
    func testUnitTestBundleLoads() {
        XCTAssertNotNil(Bundle(for: SmokeTests.self).bundleIdentifier)
    }
}
