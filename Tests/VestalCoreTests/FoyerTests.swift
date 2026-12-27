import Foundation
import VestalCore
import XCTest

final class FoyerTests: XCTestCase {
    func testHealthArgvKeepsTheURLAsOneArgument() {
        let config = runtimeConfig(hosts: #"[{"name": "box", "url": "https://box.example; rm -rf ~"}]"#)
        XCTAssertEqual(config.sources["host:box"]?.argv,
                       ["foyer-api", "--host", "https://box.example; rm -rf ~", "/api/health"])
    }
}
