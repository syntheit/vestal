import Foundation
@testable import VestalCore
import XCTest

/// Help, options and errors work the same in every command.
final class CommandLineTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws { dir = try makeTemporaryDirectory() }

    private func run(_ arguments: String...) -> CLI.Output { runVestal(arguments, home: dir) }

    private func error(_ output: CLI.Output) throws -> [String: String] {
        XCTAssertEqual(output.stdout, "")
        return try XCTUnwrap(JSONDecoder().decode([String: [String: String]].self, from: Data(output.stderr.utf8))["error"])
    }

    func testEveryCommand() throws {
        for (name, syntax) in CLI.commands {
            // Help, also where it is run with other arguments.
            XCTAssertTrue(syntax.usage.hasPrefix("usage: vestal \(name)"), name)
            let help = CLI.Output(status: 0, stdout: syntax.help + "\n")
            for ask in [run(name, "--help"), run(name, "-h"), run("help", name)] { XCTAssertEqual(ask, help, name) }
            // `--help` after `--then` is the chained command's.
            if name == "claude-statusline" { continue }
            XCTAssertEqual(run(name, "x", "--help"), help, name)

            XCTAssertEqual(run(name, "--bogus").status, 2, name)
            let failed = run(name, "--json", "--bogus")
            XCTAssertEqual(failed.status, 2, name)
            XCTAssertEqual(try error(failed)["code"], "usage", name)

            for option in syntax.options {
                XCTAssertThrowsError(try syntax.read(["--\(option)x"])) {
                    XCTAssertTrue(($0 as? CLIError)?.suggestions.contains("--\(option)") == true, "\(name) \(option): \($0)")
                }
            }
            for option in syntax.values.union(syntax.lists) {
                XCTAssertEqual(try syntax.read(["--\(option)=a=b"])[option], "a=b")
                XCTAssertEqual(try syntax.read(["--\(option)", "a=b"])[option], "a=b")
                XCTAssertThrowsError(try syntax.read(["--\(option)"]))
            }
            for option in syntax.flags { XCTAssertThrowsError(try syntax.read(["--\(option)=yes"])) }
        }
    }

    /// The usage and docs/reference/cli.md name exactly the options a command takes.
    func testTheOptionsAreDocumented() throws {
        let docs = try String(contentsOf: Fixture.repository("docs/reference/cli.md"), encoding: .utf8)
        func options(_ text: String) -> Set<String> {
            Set(text.matches(of: #/--([a-z][a-z-]*)/#).map { String($0.1) })
        }
        for (name, syntax) in CLI.commands {
            // A line, or the first cell of a table row, that is the command.
            let synopses = docs.split(separator: "\n").filter { $0.hasPrefix("`vestal \(name)") || $0.hasPrefix("| `vestal ") }
                .flatMap { line in
                    (line.hasPrefix("|") ? line.dropFirst(2).components(separatedBy: " | ")[0] : String(line))
                        .matches(of: #/`vestal ([^`]*)`/#).map { String($0.1) }
                }
                .filter { $0 == name || $0.hasPrefix(name + " ") }
            XCTAssertFalse(synopses.isEmpty, name)
            XCTAssertEqual(synopses.reduce(into: Set<String>()) { $0.formUnion(options($1)) }, syntax.options, "cli.md: \(name)")
            XCTAssertEqual(options(syntax.usage), syntax.options, "usage: \(name)")
            for short in syntax.short.keys {
                XCTAssertTrue(syntax.usage.contains(short) && synopses.contains { $0.contains(short) }, "\(name) \(short)")
            }
        }
    }

    func testReading() throws {
        let syntax = CommandSyntax(usage: "", operands: 2, flags: ["all"], values: ["press", "at"], lists: ["only"], short: ["-n": "all"])
        let given = try syntax.read(["a", "--press", "h", "--only", "x", "y", "--press=2", "-n", "-", "--at", "-5"])
        XCTAssertEqual(given.operands, ["a", "-"])
        XCTAssertEqual(given.all("press"), ["h", "2"])
        XCTAssertEqual(given["press"], "2")
        XCTAssertEqual(given.all("only"), ["x", "y"])
        XCTAssertEqual(given["at"], "-5")
        XCTAssertTrue(given.has("all"))
        XCTAssertEqual(try syntax.read(["--only=x", "y", "--", "--all"]).operands, ["y", "--all"])
        for bad in [["a", "b", "c"], ["-x"], ["-all"], ["--only"], ["--only", "--all"], ["--n"]] { XCTAssertThrowsError(try syntax.read(bad), "\(bad)") }

        // `-1` is an expression.
        XCTAssertEqual(run("eval", "-1", "-n").stdout, "-1\n")
        // The last of the data modes counts.
        XCTAssertEqual(try RenderCommands.parse(["--fetch", "--data", "d", "--cached"]).mode, .cached)
        XCTAssertEqual(try RenderCommands.parse(["--cached", "--data=d"]).mode, .fixtures("d"))
        XCTAssertEqual(try RenderCommands.parse(["c.json"]).configPath, "c.json")
    }

    func testWhereHelpAndOptionsStop() throws {
        // After `--then` and `--`, `--help` is not for vestal.
        XCTAssertEqual(CLI.parse(["claude-statusline", "--then", "x", "--help"]),
                       .command(.claudeStatusLine(["--then", "x", "--help"])))
        XCTAssertEqual(CLI.parse(["eval", "--", "-h"]), .command(.eval(["--", "-h"])))
        // Without --dry-run this would press the key on the running dashboard.
        XCTAssertEqual(run("press", "k", "--view", "main").status, 2)
        XCTAssertEqual(try error(run("vresion", "--json"))["suggestion"], "version")
    }

    func testLookupErrorsAsJSON() throws {
        let config = dir.path + "/c.json"
        try Data(#"{"views": {"focus": {"children": ["clock"]}}}"#.utf8).write(to: URL(fileURLWithPath: config))
        for (output, suggestion) in [
            (run("render", "--view", "focsu", "--json", "--config", config), "focus"),
            (run("screenshot", "a.png", "--view", "focsu", "--json", "--config", config), "focus"),
            (run("press", "k", "--dry-run", "--view", "focsu", "--json", "--config", config), "focus"),
            (run("explain", "clokc", "--json", "--config", config), "clock"),
            (run("gallery", "--only", "clokc", "--samples", SampleTests.directory, "--json"), "clock"),
            (run("fetch", "wether", "--json", "--config", config), "weather"),
        ] {
            XCTAssertEqual(output.status, 4)
            let error = try error(output)
            XCTAssertEqual(error["code"], "not-found")
            XCTAssertEqual(error["suggestion"], suggestion)
        }
        // The views are named, also when none is close.
        XCTAssertEqual(try error(run("render", "--view", "nope", "--json", "--config", config))["message"],
                       #"no view named "nope" (the config has: focus, main)"#)
        // eval has its own form, on stdout.
        let eval = run("eval", ".", "--source", "wether", "--json", "--config", config)
        XCTAssertEqual(eval.status, 4)
        XCTAssertTrue(eval.stdout.hasPrefix(#"{"error":{"kind":"not-found""#), eval.stdout)
    }
}
