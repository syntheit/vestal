import Foundation
@testable import VestalCore
import XCTest

/// What `AnyJSON.parse` reads, refuses and says.
final class JSONParserTests: XCTestCase {
    /// Every JSON file of the repository reads as Foundation reads it, but for
    /// twice.json: it has keys written twice, and Foundation takes the first.
    func testEveryDocumentReadsAsWithFoundation() throws {
        var count = 0
        for folder in ["examples", "Resources", "Tests/VestalCoreTests/Fixtures", "docs"] {
            let root = Fixture.repository(folder)
            for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            where file.pathExtension == "json" && file.lastPathComponent != "twice.json" {
                let data = try Data(contentsOf: file)
                let expected = try JSONDecoder().decode(AnyJSON.self, from: data)
                XCTAssertTrue(try AnyJSON.parse(data).get() == expected, file.path)
                count += 1
            }
        }
        XCTAssertGreaterThan(count, 100)
    }

    /// Odd and malformed texts, in Fixtures/json-parse.golden.txt.
    func testOddTexts() throws {
        var lines = Self.texts.map { "\($0.debugDescription)  \(Self.result(Data($0.utf8)))" }
        lines += Self.bytes.map { name, bytes in "<\(name)>  \(Self.result(Data(bytes)))" }
        try assertGolden(lines.joined(separator: "\n") + "\n", "json-parse.golden.txt")
    }

    private static func result(_ data: Data) -> String {
        switch AnyJSON.parse(data) {
        case .success(let value):
            let text = "\(value)".replacingOccurrences(of: "VestalCore.AnyJSON.", with: "")
            return "= " + (text.count > 60 ? text.prefix(60) + "…" : text)
        case .failure(let error): return "! \(error.line.map(String.init) ?? "-"):\(error.column.map(String.init) ?? "-") \(error.message)"
        }
    }

    private static let texts = [
        // Numbers
        "0", "-0", "-0.0", "1.0", "1.5", "1e3", "1E+3", "1e-3", "10e-1", "1e18", "1e19", "1e30", "0.1", "-12.75e2",
        "9007199254740993", "9007199254740993.0", "9223372036854775807", "9223372036854775808", "-9223372036854775808",
        "-9223372036854775809", "12345678901234567890", "1.7976931348623157e308", "1e400", "-1e400", "1e-400", "5e-324",
        "01", "-01", "00", "-", "+1", ".5", "1.", "1.e3", "1e", "1e+", "1x", "0x10", "1 2", "nan", "NaN", "Infinity", "-Infinity",
        // Words
        "true", "false", "null", "True", "tru", "nul", "nulls", "truefalse", "x",
        // Strings
        #""""#, #""a\"\\\/\b\f\n\r\tz""#, #""\u00e9\u0000""#, #""\ud83d\ude00""#, #""\ud83d""#, #""\ude00""#, #""\ud83dx""#,
        #""\ud83d\u0041""#, #""\u12""#, #""\u12g4""#, #""\x""#, #""abc"#, #""abc\"#, #""abc\""#, "\"a\tb\"", "\"a\nb\"", "\"\u{7f}\"", "'a'",
        // Containers
        "[]", "{}", " [ 1 , 2 ] ", "[1,]", "[,1]", "[1,,2]", "[1 2]", "[1", "[1,", "[", "]", "[1]]", "[1}", "{", "}", "{\"a\"", "{\"a\":",
        "{\"a\":}", "{\"a\":1", "{\"a\":1,", "{\"a\":1,}", "{\"a\":1 , }", "{a:1}", "{1:2}", "{,}", "{\"a\" 1}", "{\"a\":1 \"b\":2}", "{\"a\":1}}",
        "{\"a\":1,\"a\":2}", "{\"a\":{\"b\":1,\"b\":[2]},\"a\":{\"c\":3}}",
        // Places
        "", " \n\t", "{\n  \"a\": x\n}", "{\r\n  \"a\": x\r\n}", "{\r  \"a\": x\r}", "{\"\u{e9}\u{1F600}\": x}", "// c\n1", "1 // c", "/* c */ 1",
        "{\n  \"a\": [1, 2\n", "{\"a\": 1,}\nx", "\u{feff}\u{feff}1", "\u{a0}1",
    ]

    private static let bytes: [(String, [UInt8])] = [
        ("byte order mark", [0xEF, 0xBB, 0xBF] + "{\"a\": x}".utf8),
        ("stray byte in a string", [0x22, 0x61, 0xFF, 0x22]),
        ("cut character in a string", [0x22, 0xF0, 0x9F, 0x98, 0x22]),
        ("surrogate in UTF-8", [0x22, 0xED, 0xA0, 0x80, 0x22]),
        ("stray byte", [0x5B, 0xFF, 0x5D]),
        ("zero after the end", [0x31, 0x00]),
        ("UTF-16", [0xFF, 0xFE, 0x5B, 0x00, 0x31, 0x00, 0x5D, 0x00]),
        ("UTF-16 without a mark", [0x5B, 0x00, 0x31, 0x00, 0x5D, 0x00]),
        ("250 lists", Array((String(repeating: "[", count: 250) + String(repeating: "]", count: 250)).utf8)),
        ("300 lists", Array((String(repeating: "[", count: 300) + String(repeating: "]", count: 300)).utf8)),
        ("600 lists", Array((String(repeating: "[", count: 600) + String(repeating: "]", count: 600)).utf8)),
    ]
}
