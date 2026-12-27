import VestalCore
import XCTest

/// The media widget's AppleScript comes from the configured player.
final class MediaScriptTests: XCTestCase {
    func testQuoting() {
        XCTAssertEqual(MediaScript.quoted("Spotify"), #""Spotify""#)
        XCTAssertEqual(MediaScript.quoted(""), #""""#)
        XCTAssertEqual(MediaScript.quoted(#"a "b" c"#), #""a \"b\" c""#)
        XCTAssertEqual(MediaScript.quoted(#"back\slash"#), #""back\\slash""#)
        XCTAssertEqual(MediaScript.quoted("one\ntwo\r\nthree\tfour"), #""one\ntwo\r\nthree\tfour""#)
        XCTAssertEqual(MediaScript.quoted("Música 🎵"), "\"Música 🎵\"")
    }

    /// A name that tries to close the literal stays inside it: every quote
    /// in the result is escaped except the two delimiters.
    func testANameCannotEscapeTheLiteral() {
        let name = #"Spotify" to quit"# + "\n" + #"do shell script "touch /x"#
        let quoted = MediaScript.quoted(name)
        XCTAssertTrue(quoted.hasPrefix("\"") && quoted.hasSuffix("\""))
        let inner = quoted.dropFirst().dropLast()
        XCTAssertFalse(inner.contains("\n"))
        var escaped = false
        for ch in inner {
            if escaped { escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            XCTAssertNotEqual(ch, "\"", "an unescaped quote would end the literal")
        }
        XCTAssertFalse(escaped, "a trailing backslash would escape the closing quote")
    }

    func testAScriptRunsAgainUnlessThePlayerMayHaveHeardIt() {
        XCTAssertTrue(MediaScript.runsAgain(after: -600), "the application isn't running")
        XCTAssertTrue(MediaScript.runsAgain(after: -609), "the connection is invalid")
        XCTAssertFalse(MediaScript.runsAgain(after: -1712), "a timeout: play/pause would toggle twice")
    }

    func testScriptsNameThePlayer() {
        XCTAssertEqual(MediaScript.playPause(player: "Spotify"), "tell application \"Spotify\" to playpause")
        XCTAssertEqual(MediaScript.playPause(player: #"My "Player""#),
                       #"tell application "My \"Player\"" to playpause"#)
        let script = MediaScript.track(player: "Music")
        XCTAssertTrue(script.hasPrefix(#"if application "Music" is not running then return "off""#))
        XCTAssertTrue(script.contains("\ntell application \"Music\"\n"))
        XCTAssertFalse(script.contains("Spotify"))
    }
}
