import Foundation
@testable import VestalCore
import XCTest

/// The positions check-config reports, and its did-you-mean.
final class JSONPositionsTests: XCTestCase {
    private func positions(_ text: String) throws -> JSONPositions {
        try JSONPositions.read(Data(text.utf8)).get().positions
    }

    private func at(_ line: Int, _ column: Int) -> JSONPosition {
        JSONPosition(line: line, column: column)
    }

    func testMembersAreAtTheirKeysAndElementsAtTheirValues() throws {
        let found = try positions("""
        {
          "a": 1,
          "b": { "c": [10, [20, 30], {"d": null}] }
        }
        """)
        XCTAssertEqual(found.position(of: ""), at(1, 1))
        XCTAssertEqual(found.position(of: "/a"), at(2, 3))
        XCTAssertEqual(found.position(of: "/b"), at(3, 3))
        XCTAssertEqual(found.position(of: "/b/c"), at(3, 10))
        XCTAssertEqual(found.position(of: "/b/c/0"), at(3, 16))
        XCTAssertEqual(found.position(of: "/b/c/1"), at(3, 20))
        XCTAssertEqual(found.position(of: "/b/c/1/0"), at(3, 21))
        XCTAssertEqual(found.position(of: "/b/c/1/1"), at(3, 25))
        XCTAssertEqual(found.position(of: "/b/c/2"), at(3, 30))
        XCTAssertEqual(found.position(of: "/b/c/2/d"), at(3, 31))
    }

    func testAByteOrderMarkTakesNoColumn() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(#"{"a": {"b": 2}}"#.utf8))
        let found = try JSONPositions.read(data).get().positions
        XCTAssertEqual(found.position(of: ""), at(1, 1))
        XCTAssertEqual(found.position(of: "/a"), at(1, 2))
        XCTAssertEqual(found.position(of: "/a/b"), at(1, 8))
    }

    func testEscapesInKeysAndValues() throws {
        let found = try positions(#"""
        {"q\"uote": "x\\\"y", "caf\u00e9": 1, "a/b": {"m~n": 2}, "\ud83d\ude00": 3, "é": [4], "z": 5}
        """#)
        XCTAssertEqual(found.position(of: "/q\"uote"), at(1, 2))
        XCTAssertEqual(found.position(of: "/caf\u{e9}"), at(1, 23))
        XCTAssertEqual(found.position(of: "/a~1b"), at(1, 39))
        XCTAssertEqual(found.position(of: "/a~1b/m~0n"), at(1, 47))
        XCTAssertEqual(found.position(of: "/\u{1F600}"), at(1, 58))
        // Multi-byte characters take one column each.
        XCTAssertEqual(found.position(of: "/\u{e9}"), at(1, 77))
        XCTAssertEqual(found.position(of: "/\u{e9}/0"), at(1, 83))
        XCTAssertEqual(found.position(of: "/z"), at(1, 87))
    }

    func testEveryLineEndingEndsALine() throws {
        for newline in ["\n", "\r\n", "\r"] {
            let found = try positions("{" + newline + "  \"a\": [1," + newline + "    2]" + newline + "}")
            XCTAssertEqual(found.position(of: "/a"), at(2, 3), newline.debugDescription)
            XCTAssertEqual(found.position(of: "/a/1"), at(3, 5), newline.debugDescription)
        }
    }

    func testNearestAncestorForAMissingPointer() throws {
        let found = try positions("{\n  \"widgets\": {\n    \"clock\": {}\n  }\n}")
        XCTAssertEqual(found.position(of: "/widgets/clock/zone"), at(3, 5))
        XCTAssertEqual(found.position(of: "/views/main"), at(1, 1))
    }

    /// A repeated key: the later one counts, and that is where it is.
    func testRepeatedKeys() throws {
        let (tree, found) = try JSONPositions.read(Data(#"{"a": {"b/": 1, "b/": 2, "b/": 3}, "c": [], "c": null}"#.utf8)).get()
        XCTAssertEqual(tree, .object(["a": .object(["b/": .int(3)]), "c": .null]))
        XCTAssertEqual(found.duplicates.map(\.pointer), ["/a/b~1", "/a/b~1", "/c"])
        XCTAssertEqual(found.duplicates.map(\.position), [at(1, 17), at(1, 26), at(1, 45)])
        XCTAssertEqual(found.duplicates.map(\.first), [.int(1), .int(2), .array([])])
        XCTAssertEqual(found.duplicates.map(\.last), [.int(2), .int(3), .null])
        XCTAssertEqual(found.position(of: "/c"), at(1, 45))
    }

    func testPointers() {
        XCTAssertEqual(JSONPositions.pointer([]), "")
        XCTAssertEqual(JSONPositions.pointer(["widgets", "a/b", "m~n", "0"]), "/widgets/a~1b/m~0n/0")
    }

    // MARK: Did you mean

    func testDistanceCountsASwapOnce() {
        XCTAssertEqual(DidYouMean.distance("round", "rond"), 1)
        XCTAssertEqual(DidYouMean.distance("agenda", "agnda"), 1)
        XCTAssertEqual(DidYouMean.distance("clock", "colck"), 1)
        XCTAssertEqual(DidYouMean.distance("", "abc"), 3)
        XCTAssertEqual(DidYouMean.distance("kitten", "sitting"), 3)
    }

    func testSuggestions() {
        let keys = ["version", "hotkey", "theme", "sources", "widgets", "views", "platform"]
        XCTAssertEqual(DidYouMean.suggestions(for: "hotkeys", among: keys), ["hotkey"])
        XCTAssertEqual(DidYouMean.suggestions(for: "Widgets", among: keys), ["widgets"], "case is ignored")
        XCTAssertEqual(DidYouMean.suggestions(for: "view", among: keys), ["views"])
        XCTAssertEqual(DidYouMean.suggestions(for: "zzz", among: keys), [])
        XCTAssertEqual(DidYouMean.suggestions(for: "x", among: ["tz", "x"]), [], "never the input itself, and nothing from nothing")
        // A shared prefix of three counts, however far apart.
        XCTAssertEqual(DidYouMean.suggestions(for: "backgroundColour", among: ["background", "palette"]), ["background"])
        // Best three, closest first.
        XCTAssertEqual(DidYouMean.suggestions(for: "abcd", among: ["abce", "abxx", "abcde", "abc", "zzzz"]),
                       ["abcde", "abc", "abce"])
        XCTAssertEqual(DidYouMean.phrase(["a"]), "did you mean \"a\"?")
        XCTAssertEqual(DidYouMean.phrase(["a", "b", "c"]), "did you mean \"a\", \"b\" or \"c\"?")
        XCTAssertNil(DidYouMean.phrase([]))
    }
}
