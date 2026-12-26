import XCTest
@testable import VestalCore

final class PictureCacheTests: XCTestCase {
    /// What was asked to be decoded, `nil` for a picture taken as it is.
    private final class Decoder {
        var sizes: [PictureSize?] = []
        var file: PictureSize? = PictureSize(width: 2000, height: 1000)
        var fails = false

        func cache(budget: Int = 64 << 20) -> PictureCache<String> {
            PictureCache(budget: budget, fileSize: { _ in self.file }, decode: { path, size in
                self.sizes.append(size)
                return self.fails ? nil : (path, size ?? self.file ?? PictureSize(width: 300, height: 300))
            })
        }
    }

    func testPicturesAreDecodedAtTheSizeDrawn() {
        let decoder = Decoder()
        let cache = decoder.cache()
        XCTAssertEqual(cache.picture("/none/a", width: 200, height: 200, fit: "contain"), "/none/a")
        // Covering takes more; then the smaller one uses what is there.
        XCTAssertNotNil(cache.picture("/none/a", width: 200, height: 200, fit: "cover"))
        XCTAssertNotNil(cache.picture("/none/a", width: 200, height: 200, fit: "contain"))
        // Never more than the file has.
        XCTAssertNotNil(cache.picture("/none/a", width: 5000, height: 5000, fit: "cover"))
        XCTAssertNotNil(cache.picture("/none/a", width: 9000, height: 9000, fit: "cover"))
        XCTAssertEqual(decoder.sizes, [PictureSize(width: 200, height: 100), PictureSize(width: 400, height: 200), nil])
        XCTAssertEqual(cache.bytes, 2000 * 1000 * 4)
    }

    func testTooManyPixelsAreNotDecoded() {
        let decoder = Decoder()
        let cache = decoder.cache()
        decoder.file = PictureSize(width: 10_000, height: 10_000)
        XCTAssertNil(cache.picture("/none/bomb", width: 100, height: 100, fit: "cover"))
        XCTAssertEqual(decoder.sizes, [])
        decoder.file = PictureSize(width: 8160, height: 6144)
        XCTAssertNotNil(cache.picture("/none/photo", width: 100, height: 100, fit: "cover"))
        // A format whose header can't be read is still tried.
        decoder.file = nil
        XCTAssertNotNil(cache.picture("/none/unknown", width: 100, height: 100, fit: "cover"))
        XCTAssertNotNil(cache.picture("/none/unknown", width: 900, height: 900, fit: "cover"))
        XCTAssertEqual(decoder.sizes.count, 2)
    }

    func testThePictureDrawnLeastRecentlyMakesRoom() {
        let decoder = Decoder()
        decoder.file = PictureSize(width: 10, height: 100)
        let cache = decoder.cache(budget: 3 * 4000)
        func draw(_ path: String) { XCTAssertNotNil(cache.picture(path, width: 100, height: 100, fit: "cover")) }
        for path in ["/none/a", "/none/b", "/none/c", "/none/a", "/none/d"] { draw(path) }
        XCTAssertEqual(cache.bytes, 3 * 4000)
        XCTAssertEqual(decoder.sizes.count, 4)
        draw("/none/a")
        XCTAssertEqual(decoder.sizes.count, 4, "a was drawn after b")
        draw("/none/b")
        XCTAssertEqual(decoder.sizes.count, 5)
        // One picture over the budget is kept while it is the last one drawn.
        decoder.file = PictureSize(width: 200, height: 200)
        draw("/none/large")
        draw("/none/large")
        XCTAssertEqual(decoder.sizes.count, 6)
        XCTAssertEqual(cache.bytes, 100 * 100 * 4)
    }

    func testAFailedPictureIsTriedAgainWhenItsFileChanges() throws {
        let decoder = Decoder()
        decoder.fails = true
        let cache = decoder.cache()
        let file = try makeTemporaryDirectory().appendingPathComponent("a.png").path
        func draw() -> String? { cache.picture(file, width: 100, height: 100, fit: "cover") }
        XCTAssertNil(draw())
        XCTAssertNil(draw())
        XCTAssertEqual(decoder.sizes.count, 1)
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        XCTAssertNil(draw())
        XCTAssertNil(draw())
        XCTAssertEqual(decoder.sizes.count, 2)
        decoder.fails = false
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: file)
        XCTAssertEqual(draw(), file)
    }
}
