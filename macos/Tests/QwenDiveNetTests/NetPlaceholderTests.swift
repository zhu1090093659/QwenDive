import XCTest
@testable import QwenDiveNet

final class NetPlaceholderTests: XCTestCase {
    func testPlaceholderBuilds() {
        let t = PlaceholderTransport()
        XCTAssertNotNil(t)
    }
}
