import XCTest
@testable import QwenDivePlatform

final class PlatformPlaceholderTests: XCTestCase {
    func testPlaceholderBuilds() {
        let p = PlaceholderPlatform()
        XCTAssertNotNil(p)
    }
}
