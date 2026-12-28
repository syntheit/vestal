import Foundation
import VestalCore
import XCTest

/// `vestal docs`, and the embedded Markdown it prints.
final class DocsTests: XCTestCase {
    /// EmbeddedDocs.swift is AGENTS.md, docs/reference/*.md and docs/guide/*.md.
    /// After editing them: `python3 nix/gen.py`.
    func testEmbeddedDocsMatchTheMarkdown() throws {
        var expected = ["agents": try String(contentsOf: Fixture.repository("AGENTS.md"), encoding: .utf8)]
        for folder in ["docs/reference", "docs/guide"] {
            let directory = Fixture.repository(folder)
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".md") {
                expected[String(name.dropLast(3))] = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            }
        }
        XCTAssertEqual(Set(EmbeddedDocs.topics.keys), Set(expected.keys), "run `python3 nix/gen.py`")
        for (topic, text) in expected {
            XCTAssertEqual(EmbeddedDocs.topics[topic], text, "\(topic) drifted: run `python3 nix/gen.py`")
        }
        XCTAssertTrue(Set(expected.keys).isSuperset(of: ["agents", "config", "cli"]))
    }

    /// Every documented topic exists.
    func testEveryTopicOfTheSpecExists() {
        for topic in ["agents", "config", "expressions", "functions", "sources", "widgets", "templates", "presets",
                      "styling", "icons", "views", "keys", "actions", "render-model", "protocol", "cli", "recipes",
                      "first-dashboard", "config-syntax"] {
            XCTAssertEqual(DocsCommand.run([topic]).status, 0, topic)
        }
        XCTAssertFalse(EmbeddedDocs.topics["agents"]!.contains("DRAFT"), "AGENTS.md is final")
    }

    /// The generated families: one page per source type, widget type,
    /// preset and recipe.
    func testFamilies() {
        for type in SchemaRegistry.allSourceTypes {
            let page = DocsCommand.run(["source/\(type.name)"])
            XCTAssertEqual(page.status, 0, type.name)
            XCTAssertTrue(page.stdout.hasPrefix("# Source `\(type.name)`"), page.stdout)
        }
        for type in SchemaRegistry.allWidgetTypes {
            let page = DocsCommand.run(["widget/\(type.name)"])
            XCTAssertEqual(page.status, 0, type.name)
            XCTAssertTrue(page.stdout.contains("\n## Fields\n"), type.name)
            for key in type.keys { XCTAssertTrue(page.stdout.contains("| `\(key.name)` |"), "\(type.name).\(key.name)") }
        }
        // The prose section comes along, with its example.
        let gauge = DocsCommand.run(["widget/gauge"]).stdout
        XCTAssertTrue(gauge.contains("```json\n{ \"type\": \"gauge\""), gauge)
        XCTAssertTrue(gauge.contains("| `sweep` | number | `270` | literal † |"), gauge)
        XCTAssertTrue(gauge.contains("| `text` | string | `\"{{ $value \\| round }}\"` | text |"), gauge)
        XCTAssertTrue(DocsCommand.run(["widget/spotify"]).stdout.hasPrefix("# Widget `media`"), "aliases work")
        XCTAssertTrue(DocsCommand.run(["source/system"]).stdout.contains("\"cpu\": { \"percent\""), "the data shape")

        for name in TemplateRegistry.standard.builtins.keys {
            let page = DocsCommand.run(["preset/\(name)"])
            XCTAssertEqual(page.status, 0, name)
            XCTAssertFalse(page.stdout.contains("\"params\":"), "\(name): its JSON is left out")
        }
        // Its JSON, and the compact body, come with --json.
        for (name, compact) in [("clock", true), ("problems", false)] {
            guard case .success(let page) = AnyJSON.parse(Data(DocsCommand.run(["preset/\(name)", "--json"]).stdout.utf8)) else { return XCTFail(name) }
            XCTAssertEqual(page.objectValue?["template"], TemplateRegistry.standard.builtins[name]?.json)
            XCTAssertEqual(page.objectValue?["compact"] != nil, compact, name)
        }
        let stat = DocsCommand.run(["preset/stat"]).stdout
        XCTAssertTrue(stat.contains("| `value` | string | required | expr |"), stat)

        let typo = DocsCommand.run(["widget/guage"])
        XCTAssertEqual(typo.status, 4)
        XCTAssertTrue(typo.stderr.hasPrefix("vestal: no docs topic 'widget/guage'; did you mean \"widget/gauge\""), typo.stderr)
        XCTAssertEqual(DocsCommand.run(["recipe/nope"]).status, 4)
        XCTAssertEqual(DocsCommand.run(["nope/x"]).status, 4)

        let recipes = DocsCommand.run(["recipes"]).stdout
        for recipe in DocsCommand.recipes { XCTAssertTrue(recipes.contains("| `recipe/\(recipe.name)` |"), recipe.name) }
    }

    /// Every parameter of a preset or a source has a description and a
    /// default, and the topic, the page and `config` have the same table.
    func testEveryParameterHasADescriptionAndADefault() {
        let presets = DocsCommand.run(["presets"]).stdout, sources = DocsCommand.run(["sources"]).stdout
        let config = DocsCommand.run(["config"]).stdout
        let types = SchemaRegistry.allSourceTypes
            + SchemaRegistry.allWidgetTypes.filter { TemplateRegistry.standard.builtins[$0.name] != nil }
        for type in types {
            for key in type.keys {
                let label = "\(type.name).\(key.name)"
                XCTAssertFalse(key.description.isEmpty || key.description.hasPrefix("The \(key.name) parameter ("), label)
                let common = ["transform", "history", "maxAge", "cache"].contains(key.name) || key.description.hasPrefix("Ignored")
                XCTAssertTrue(common || key.required || key.defaultValue != nil || key.description.contains("Default: "), "\(label) says no default")
            }
        }
        for (family, topic, names) in [("preset/", presets, TemplateRegistry.standard.builtins.values.filter { !$0.isSource }.map(\.name)),
                                       ("source/", sources, SchemaRegistry.allSourceTypes.map(\.name))] {
            for name in names {
                let page = DocsCommand.run([family + name]).stdout.components(separatedBy: "\n")
                let start = page.lastIndex { $0 == "## Parameters" || $0 == "## Keys" } ?? 0
                let table = page[start...].filter { $0.hasPrefix("|") }.joined(separator: "\n")
                XCTAssertTrue(topic.contains("\n### `\(name)`\n"), "\(name) has a section")
                XCTAssertTrue(topic.contains(table), "\(name): the topic has another table")
                if family == "source/" { XCTAssertTrue(config.contains(table), name) }
            }
        }
    }

    /// Every source type's page shows its data, or says that it is what was read.
    func testEverySourceShowsItsData() {
        for type in SchemaRegistry.allSourceTypes {
            let page = DocsCommand.run(["source/\(type.name)"]).stdout
            XCTAssertTrue(page.contains("```jsonc\n") || page.contains("The data is "), type.name)
        }
        XCTAssertTrue(DocsCommand.run(["preset/dockerPs"]).stdout.contains("\"kind\": \"up\""), "a data pack's preset page too")
    }

    /// A family member by its bare name: a preset first, and topics before all.
    func testBareNames() {
        let headlines = DocsCommand.run(["headlines"])
        XCTAssertEqual(headlines.status, 0)
        XCTAssertTrue(headlines.stdout.hasPrefix(DocsCommand.run(["preset/headlines"]).stdout), headlines.stdout)
        XCTAssertTrue(headlines.stdout.hasSuffix("\nAlso: `vestal docs widget/headlines`, `vestal docs recipe/headlines`.\n"), headlines.stdout)
        XCTAssertEqual(DocsCommand.run(["list"]), DocsCommand.run(["widget/list"]))
        XCTAssertEqual(DocsCommand.run(["http"]), DocsCommand.run(["source/http"]))
        XCTAssertEqual(DocsCommand.run(["spotify"]), DocsCommand.run(["widget/spotify"]))
        XCTAssertTrue(DocsCommand.run(["cli"]).stdout.hasPrefix(EmbeddedDocs.topics["cli"]!))
        XCTAssertTrue(DocsCommand.run(["headlnes"]).stderr.contains("did you mean \"headlines\""))
    }

    /// Every registered vestal function is documented in functions.md, and
    /// the legacy helpers only with --legacy.
    func testFunctions() throws {
        let plain = DocsCommand.run(["functions"]).stdout
        let legacy = DocsCommand.run(["functions", "--legacy"]).stdout
        XCTAssertFalse(plain.contains("`kv_legacy(item; defaultSource)`"), plain)
        XCTAssertTrue(plain.contains("`path_get/1`"), plain)
        XCTAssertTrue(plain.contains("vestal docs functions --legacy"), plain)
        XCTAssertTrue(legacy.contains("`kv_legacy(item; defaultSource)`"), legacy)
        let prose = EmbeddedDocs.topics["functions"]!
        let generated = try XCTUnwrap(legacy.range(of: "\n## Every vestal function\n"))
        let listLine = legacy[generated.upperBound...].split(separator: "\n").dropFirst().first ?? ""
        let names = Set(listLine.split(separator: ",").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " `")).split(separator: "/").first.map(String.init) ?? ""
        })
        XCTAssertGreaterThan(names.count, 35, "\(names)")
        for name in names { XCTAssertTrue(prose.contains("`\(name)"), "functions.md doesn't document \(name)") }
        XCTAssertTrue(plain.contains("\n## jq builtins\n"), plain)
        XCTAssertTrue(plain.contains("`sort_by/1`"), plain)
    }

    func testEveryTopicHasASummary() {
        for topic in DocsCommand.topicNames {
            XCTAssertNotNil(DocsCommand.summaries[topic], topic)
        }
    }

    func testIndexAndTopics() {
        let index = DocsCommand.run([])
        XCTAssertEqual(index.status, 0)
        XCTAssertTrue(index.stdout.contains("Start with `vestal docs agents`."), index.stdout)
        XCTAssertTrue(index.stdout.contains("\n  agents  "), index.stdout)

        let agents = DocsCommand.run(["agents"])
        XCTAssertEqual(agents, DocsCommand.Output(status: 0, stdout: EmbeddedDocs.topics["agents"]!))

        // The config topic ends with the generated key reference.
        let config = DocsCommand.run(["config"]).stdout
        XCTAssertTrue(config.hasPrefix(EmbeddedDocs.topics["config"]!), "prose first")
        XCTAssertTrue(config.contains("\n## Keys\n"), config)
        XCTAssertTrue(config.contains("\n### Widget `media` (alias: `spotify`)\n"), config)
        XCTAssertTrue(config.contains("\n### Source `hackerNews`\n"), config)
        XCTAssertTrue(config.contains("| `maxEvents` | integer ≥ 1 | `5` | literal |"), config)
        XCTAssertTrue(config.contains("`refresh` (`30m`), `when` (`always`)"), config)
        XCTAssertTrue(DocsCommand.run(["source/dockerPs"]).stdout.contains("`refresh` (`15s`), `when` (`visible`)"), "a data pack's own")
        XCTAssertTrue(DocsCommand.run(["source/timer"]).stdout.contains("`cache` (`false`)"))
        XCTAssertTrue(config.contains("| `blur` | number | 48 | literal |"), config)
        XCTAssertTrue(config.contains("| `value` | any | `.cpu.percent` | expr |"), config)
        // Every row has the five cells of its header.
        let reference = config.components(separatedBy: "\n## Keys\n").last ?? ""
        for row in reference.split(separator: "\n") where row.hasPrefix("|") {
            XCTAssertEqual(row.replacingOccurrences(of: "\\|", with: "").filter { $0 == "|" }.count, 6, String(row))
        }
    }

    func testUnknownTopicExitsFourWithASuggestion() {
        XCTAssertEqual(DocsCommand.run(["clii"]), DocsCommand.Output(
            status: 4, stderr: "vestal: no docs topic 'clii'; did you mean \"cli\"?\n`vestal docs --list` lists the topics.\n"))
        XCTAssertEqual(DocsCommand.run(["zzzz"]).stderr, "vestal: no docs topic 'zzzz'\n`vestal docs --list` lists the topics.\n")
        XCTAssertEqual(DocsCommand.run(["agent", "--json"]), DocsCommand.Output(
            status: 4, stderr: #"{"error":{"code":"unknown-topic","message":"no docs topic 'agent'","suggestion":"agents"}}"# + "\n"))
    }

    func testListSearchAndJSON() throws {
        let list = DocsCommand.run(["--list"])
        XCTAssertEqual(list.status, 0)
        XCTAssertEqual(list.stdout.split(separator: "\n").count, DocsCommand.topicNames.count + 2 * DocsCommand.families.count)
        XCTAssertTrue(list.stdout.contains("\n  widget/<name>  "), list.stdout)
        XCTAssertTrue(list.stdout.contains(" countdowns, "), list.stdout)

        let listJSON = DocsCommand.run(["--list", "--json"])
        guard case .success(let listed) = AnyJSON.parse(Data(listJSON.stdout.utf8)) else { return XCTFail(listJSON.stdout) }
        XCTAssertEqual(listed.objectValue?["topics"]?.arrayValue?.compactMap { $0.objectValue?["topic"]?.stringValue },
                       DocsCommand.topicNames)
        let families = listed.objectValue?["families"]?.arrayValue ?? []
        XCTAssertEqual(families.compactMap { $0.objectValue?["family"]?.stringValue },
                       ["source/<name>", "widget/<name>", "preset/<name>", "recipe/<name>"])
        let widgets = families[1].objectValue?["topics"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(widgets.contains("widget/list") && widgets.contains("widget/clock"), "\(widgets)")

        let topic = DocsCommand.run(["cli", "--json"])
        guard case .success(let document) = AnyJSON.parse(Data(topic.stdout.utf8)) else { return XCTFail(topic.stdout) }
        XCTAssertEqual(document, .object(["topic": .string("cli"), "text": .string(EmbeddedDocs.topics["cli"]!)]))

        let search = DocsCommand.run(["--search", "EXIT CODES"])
        XCTAssertEqual(search.status, 0)
        XCTAssertTrue(search.stdout.contains("cli:"), search.stdout)
        XCTAssertTrue(search.stdout.split(separator: "\n").allSatisfy { $0.lowercased().contains("exit codes") })
        XCTAssertEqual(DocsCommand.run(["--search", "no such text anywhere 123"]), DocsCommand.Output(
            status: 4, stderr: "vestal: no lines match 'no such text anywhere 123'\n"))
        XCTAssertEqual(DocsCommand.run(["--search", "no such text anywhere 123", "--json"]), DocsCommand.Output(status: 4, stdout: "[]\n"))

        XCTAssertEqual(DocsCommand.run(["a", "b"]).status, 2)
        XCTAssertEqual(DocsCommand.run(["--list", "cli"]).status, 2)
        XCTAssertEqual(DocsCommand.run(["--bogus"]).status, 2)
        XCTAssertEqual(DocsCommand.run(["--search"]).status, 2)
    }
}
