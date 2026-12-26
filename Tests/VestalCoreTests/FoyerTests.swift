import Foundation
import VestalCore
import XCTest

final class FoyerTests: XCTestCase {
    func testHealthArgvKeepsTheURLAsOneArgument() {
        XCTAssertEqual(AsyncData.foyerHealthArgv(url: "https://box.example; rm -rf ~"),
                       ["foyer-api", "--host", "https://box.example; rm -rf ~", "/api/health"])
    }
}
