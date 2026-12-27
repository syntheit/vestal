import Foundation
import VestalCore
import XCTest

/// The homelab presets (containers, tailnet, uptimeMonitors, backups,
/// transfers) and their data packs, against recorded, sanitized answers
/// (Fixtures/labs): the parsers, the widgets drawn from them, the `file`
/// source on a directory and the `also` and JSON `body` keys of `http`.
final class HomelabTests: XCTestCase {
    // MARK: Harness

    /// A source of the effective, expanded config.
    private func source(_ definition: String, secrets: String = "{}") throws -> SourceConfig {
        let tree = json(#"{"version":1,"secrets":\#(secrets),"sources":{"s":\#(definition)}}"#)
        return try XCTUnwrap(ConfigExpansion.expand(tree).sources["s"], definition)
    }

    /// What a widget sees of `fixture` through the source's `transform`.
    private func shaped(_ definition: String, _ fixture: String) throws -> AnyJSON {
        try SourceData.value(try Fixture.data("labs/\(fixture)"), try source(definition)).get().anyJSON
    }

    private func list(_ value: AnyJSON?) -> [[String: AnyJSON]] { (value?.arrayValue ?? []).compactMap(\.objectValue) }

    private func text(_ value: AnyJSON?) -> String? { value?.stringValue }

    private func number(_ value: AnyJSON?) -> Double? {
        switch value {
        case .int(let n)?: return Double(n)
        case .double(let d)?: return d
        default: return nil
        }
    }

    private func bool(_ value: AnyJSON?) -> Bool? {
        if case .bool(let b)? = value { return b }
        return nil
    }

    // MARK: containers

    func testDockerListReadsOneObjectPerLine() throws {
        let rows = list(try shaped(#"{"type":"dockerPs"}"#, "docker-ps.txt"))
        XCTAssertEqual(rows.map { text($0["name"]) ?? "" }, [
            "jellyfin", "immich-server", "paperless", "vaultwarden", "syncthing", "redis", "calibre-web", "old-backup-job"])
        XCTAssertEqual(rows.map { text($0["kind"]) ?? "" }, [
            "up", "up", "up", "up", "up", "unhealthy", "failed", "exited"])
        XCTAssertEqual(rows.map { text($0["text"]) ?? "" }, [
            "up 12d", "up 12d", "up 4d", "up 12d", "up ~1h", "up 45s (unhealthy)", "exited (1) 2h ago", "exited (0) 3w ago"],
                       "durations are shortened and (healthy) dropped")
        XCTAssertEqual(number(rows[6]["code"]), 1)
        XCTAssertEqual(number(rows[7]["code"]), 0)
        XCTAssertEqual(rows[0]["code"], .null)
        XCTAssertEqual(text(rows[6]["state"]), "exited")
    }

    func testPodmanListIsOneArray() throws {
        let rows = list(try shaped(#"{"type":"dockerPs","program":"podman"}"#, "podman-ps.txt"))
        XCTAssertEqual(rows.map { text($0["name"]) ?? "" }, ["web", "job"], "Names is a list in Podman")
        XCTAssertEqual(rows.map { text($0["kind"]) ?? "" }, ["up", "failed"])
        XCTAssertEqual(number(rows[1]["code"]), 137)
    }

    func testNoContainersIsAnEmptyList() throws {
        let packed = try source(#"{"type":"dockerPs"}"#)
        XCTAssertEqual(try SourceData.value(Data("".utf8), packed).get().anyJSON, .array([]))
        XCTAssertEqual(try SourceData.value(Data("\n".utf8), packed).get().anyJSON, .array([]))
    }

    func testContainerStats() throws {
        let rows = list(try shaped(#"{"type":"dockerStats"}"#, "docker-stats.txt"))
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(text(rows[0]["name"]), "jellyfin")
        XCTAssertEqual(number(rows[0]["cpu"]) ?? 0, 14.02, accuracy: 0.001)
        XCTAssertEqual(number(rows[0]["mem"]) ?? 0, 1.2 * 1_073_741_824, accuracy: 1)
        XCTAssertEqual(number(rows[3]["cpu"]) ?? -1, 0, accuracy: 0.001)
        let podman = list(try shaped(#"{"type":"dockerStats","program":"podman"}"#, "podman-stats.txt"))
        XCTAssertEqual(text(podman[0]["name"]), "web")
        XCTAssertEqual(number(podman[0]["mem"]) ?? 0, 12_500_000, accuracy: 1)
    }

    func testTheCommandNeverUsesAShellAndTheHostIsAnEnvironmentVariable() throws {
        let local = try source(#"{"type":"dockerPs"}"#)
        XCTAssertEqual(local.type, "command")
        XCTAssertEqual(local.argv, ["docker", "ps", "-a", "--format", "json"])
        XCTAssertNil(local.env?["DOCKER_HOST"], "no host: the variable is not set at all")
        XCTAssertEqual(local.parse, "raw")
        XCTAssertEqual(local.when, "visible")

        let remote = try source(#"{"type":"dockerStats","program":"podman","host":"ssh://nas"}"#)
        XCTAssertEqual(remote.argv, ["podman", "stats", "--no-stream", "--format", "json"])
        XCTAssertEqual(remote.env, ["DOCKER_HOST": "ssh://nas", "CONTAINER_HOST": "ssh://nas"])
    }

    // MARK: tailnet

    func testTailnetDevices() throws {
        let tailnet = try XCTUnwrap(try shaped(#"{"type":"tailscaleStatus"}"#, "tailscale-status.json").objectValue)
        XCTAssertEqual(text(tailnet["state"]), "Running")
        XCTAssertEqual(text(tailnet["tailnet"]), "user@example.com")
        let devices = list(tailnet["devices"])
        XCTAssertEqual(devices.map { text($0["name"]) ?? "" }, ["atlas", "edge", "nas", "phone", "tablet", "old-laptop"],
                       "this device, then the online ones by name, then the offline")
        XCTAssertEqual(bool(devices[0]["self"]), true)
        XCTAssertEqual(text(devices[0]["ip"]), "100.84.12.3", "the IPv4 address")
        XCTAssertEqual(bool(devices[1]["exitNode"]), true)
        XCTAssertEqual(bool(devices[2]["subnet"]), true)
        XCTAssertEqual(bool(devices[2]["exitNode"]), false)
        XCTAssertEqual(bool(devices[3]["active"]), false)
        XCTAssertNotNil(number(devices[3]["since"]), "an idle device says since when")
        XCTAssertEqual(text(devices[4]["name"]), "tablet", "the MagicDNS name, not the host name \"localhost\" of an iPhone")
        XCTAssertEqual(bool(devices[5]["online"]), false)
        XCTAssertEqual(bool(devices[5]["expired"]), true)
        XCTAssertNotNil(number(devices[5]["lastSeen"]))
        XCTAssertEqual(devices[0]["lastSeen"], .null, "the zero time is no time")
    }

    func testAStoppedTailnetHasNoDevices() throws {
        let tailnet = try XCTUnwrap(try shaped(#"{"type":"tailscaleStatus"}"#, "tailscale-stopped.json").objectValue)
        XCTAssertEqual(text(tailnet["state"]), "Stopped")
        XCTAssertEqual(list(tailnet["devices"]).count, 0)
    }

    // MARK: uptimeMonitors

    func testUptimeKumaPage() throws {
        let definition = #"{"type":"uptimeKuma","url":"https://status.example.com/","slug":"main"}"#
        let pack = try source(definition)
        XCTAssertEqual(pack.type, "http")
        XCTAssertEqual(pack.url, "https://status.example.com/api/status-page/main")
        XCTAssertEqual(pack.also, ["https://status.example.com/api/status-page/heartbeat/main"])

        // Its two elements: the answers of /api/status-page/<slug> and /api/status-page/heartbeat/<slug>.
        let page = try XCTUnwrap(try shaped(definition, "kuma-both.json").objectValue)
        XCTAssertEqual(text(page["window"]), "last 45 checks", "five-minute beats are not days")
        XCTAssertEqual(page["notice"], .null)
        let services = list(page["services"])
        XCTAssertEqual(services.map { text($0["name"]) ?? "" }, ["Website", "API", "Status page", "Mail"], "the page's order")
        for service in services { XCTAssertEqual(service["days"]?.arrayValue?.count, 45, text(service["name"]) ?? "") }
        XCTAssertEqual(text(services[0]["state"]), "up")
        XCTAssertEqual(number(services[0]["uptime"]), 100)
        XCTAssertEqual(number(services[1]["uptime"]) ?? 0, 99.91, accuracy: 0.0001)
        XCTAssertEqual(services[0]["incident"], .null)
        // API: one failed beat among the last 45; Mail: nine pending ones, the 29th to the 37th.
        let api = (services[1]["days"]?.arrayValue ?? []).compactMap(\.stringValue)
        XCTAssertEqual(api.filter { $0 == "bad" }.count, 1)
        let mail = (services[3]["days"]?.arrayValue ?? []).compactMap(\.stringValue)
        XCTAssertEqual(mail.filter { $0 == "warn" }.count, 9)
        XCTAssertEqual(Array(mail[27...37]), ["good"] + Array(repeating: "warn", count: 9) + ["good"])
        let incident = try XCTUnwrap(services[3]["incident"]?.objectValue)
        XCTAssertEqual(text(incident["status"]), "degraded")
        XCTAssertEqual(number(incident["at"]), 1_790_523_600, "15:40 UTC")
        XCTAssertEqual(number(incident["seconds"]), 2_700, "nine beats five minutes apart")
        XCTAssertEqual(bool(incident["ongoing"]), false)
    }

    func testAKumaMonitorWithFewBeatsIsPaddedWithEmptyBars() throws {
        let definition = #"{"type":"uptimeKuma","url":"https://s.example","slug":"x"}"#
        let both = json(#"""
        [{"publicGroupList":[{"monitorList":[{"id":7,"name":"New"},{"id":8,"name":"Silent"}]}],"incident":{"title":"Maintenance tonight","createdDate":"2026-09-27 10:00:00"}},
         {"heartbeatList":{"7":[{"status":1,"time":"2026-09-27 16:00:00.000"},{"status":2,"time":"2026-09-27 16:01:00.000"},{"status":0,"time":"2026-09-27 16:02:00.000"}]},"uptimeList":{}}]
        """#)
        let data = Data(both.canonicalData())
        let page = try XCTUnwrap(try SourceData.value(data, try source(definition)).get().anyJSON.objectValue)
        let services = list(page["services"])
        let days = (services[0]["days"]?.arrayValue ?? []).compactMap(\.stringValue)
        XCTAssertEqual(days.count, 45)
        XCTAssertEqual(Array(days.suffix(3)), ["good", "warn", "bad"])
        XCTAssertEqual(Set(days.prefix(42)), ["none"])
        XCTAssertEqual(text(services[0]["state"]), "down")
        XCTAssertEqual(services[0]["uptime"], .null)
        XCTAssertEqual(text(services[1]["state"]), "unknown", "no beats")
        XCTAssertEqual(text(page["notice"]?.objectValue?["text"]), "Maintenance tonight")
    }

    func testHealthchecksList() throws {
        let definition = #"{"type":"healthchecks","key":"k"}"#
        let pack = try source(definition)
        XCTAssertEqual(pack.url, "https://healthchecks.io/api/v3/checks/")
        XCTAssertEqual(pack.headers, ["X-Api-Key": "k"])
        let page = try XCTUnwrap(try shaped(definition, "healthchecks-checks.json").objectValue)
        let services = list(page["services"])
        XCTAssertEqual(services.map { text($0["state"]) ?? "" }, ["up", "up", "degraded", "down", "paused", "unknown"])
        XCTAssertEqual(services[0]["days"], .null, "the list has no history")
        XCTAssertEqual(number(services[0]["lastPing"]), 1_790_478_012)
        XCTAssertEqual(number(services[1]["lastPing"]) ?? 0, 1_790_397_000.123456, accuracy: 0.001, "fractional seconds")
        XCTAssertEqual(text(services[2]["incident"]?.objectValue?["status"]), "degraded")
        XCTAssertEqual(number(services[3]["incident"]?.objectValue?["at"]), 1_790_233_200, "a down check has no next ping: its last one")
        XCTAssertEqual(services[4]["incident"], .null)
        XCTAssertEqual(services[5]["lastPing"], .null)
    }

    // MARK: transfers

    func testAria2Rows() throws {
        let definition = #"{"type":"aria2"}"#
        let rows = list(try shaped(definition, "aria2-batch.json"))
        XCTAssertEqual(rows.map { text($0["name"]) ?? "" }, ["ubuntu-26.04-desktop-amd64.iso", "debian-13-netinst", "archive.tar.zst", "notes.pdf"],
                       "the file's name, the torrent's name, the name in the URL without its query")
        XCTAssertEqual(number(rows[0]["percent"]) ?? 0, 62, accuracy: 0.01)
        XCTAssertEqual(text(rows[0]["detail"]), "41.0M/s")
        XCTAssertEqual(text(rows[0]["right"]), "57s left")
        XCTAssertEqual(text(rows[0]["icon"]), "download")
        XCTAssertEqual(text(rows[1]["icon"]), "magnet")
        XCTAssertEqual(text(rows[1]["detail"]), "connecting", "a torrent with no connections yet")
        XCTAssertEqual(text(rows[2]["detail"]), "queued")
        XCTAssertEqual(text(rows[2]["right"]), "700M")
        XCTAssertEqual(text(rows[2]["color"]), "dim")
        XCTAssertEqual(text(rows[3]["detail"]), "paused")
        XCTAssertEqual(rows[3]["percent"], .null, "unknown size")
    }

    func testAria2RequestIsOneBatchWithTheSecretInEveryCall() throws {
        let plain = try source(#"{"type":"aria2"}"#)
        XCTAssertEqual(plain.method, "POST")
        XCTAssertEqual(plain.url, "http://localhost:6800/jsonrpc")
        let calls = try XCTUnwrap(plain.body?.arrayValue)
        XCTAssertEqual(calls.compactMap { $0.objectValue?["method"]?.stringValue }, ["aria2.tellActive", "aria2.tellWaiting"])
        XCTAssertEqual(calls[0].objectValue?["params"]?.arrayValue?.count, 1, "no secret: only the keys")

        let secret = try source(#"{"type":"aria2","auth":"token:{{ $secrets.aria }}"}"#)
        let first = try XCTUnwrap(secret.body?.arrayValue?.first?.objectValue?["params"]?.arrayValue)
        XCTAssertEqual(first.first, .string("token:{{ $secrets.aria }}"))
        XCTAssertEqual(first.count, 2)
    }

    func testAnAria2ErrorFailsTheFetch() throws {
        XCTAssertThrowsError(try shaped(#"{"type":"aria2"}"#, "aria2-unauthorized.json")) { error in
            XCTAssertTrue("\(error)".contains("aria2: Unauthorized"), "\(error)")
        }
    }

    // MARK: A directory of JSON files

    func testAFileSourceReadsADirectoryOfJSONFiles() async throws {
        let dir = try makeTemporaryDirectory()
        func write(_ name: String, _ content: String) throws {
            try Data(content.utf8).write(to: dir.appendingPathComponent(name))
        }
        try write("b-job.json", #"{"name":"B","ok":true}"#)
        try write("a-job.json", #"{"name":"A","_file":"mine"}"#)
        try write("half.json", #"{"name":"unfinished"#)
        try write("list.json", "[1, 2]")
        try write("notes.txt", "not json")
        try write(".hidden.json", "{}")
        try write("a-job.json.tmp", "{}")

        let data = try await LiveFetcher().fetch(SourceConfig(type: "file", path: dir.path))
        let items = try XCTUnwrap(AnyJSON.decode(data)?.arrayValue)
        XCTAssertEqual(items.count, 3, "a half-written file, a text file, a hidden file and a .tmp are skipped")
        let a = try XCTUnwrap(items[0].objectValue)
        XCTAssertEqual(text(a["name"]), "A")
        XCTAssertEqual(text(a["_file"]), "mine", "an object's own _file wins")
        XCTAssertNotNil(number(a["_modified"]))
        XCTAssertEqual(text(items[1].objectValue?["_file"]), "b-job")
        XCTAssertEqual(items[2], .array([.int(1), .int(2)]), "a list stays as it is")

        do {
            _ = try await LiveFetcher().fetch(SourceConfig(type: "file", parse: "raw", path: dir.path))
            XCTFail("a directory is only read as json")
        } catch {
            XCTAssertTrue("\(error)".contains("is a directory"), "\(error)")
        }
    }

    // MARK: http: also, and a JSON body

    func testAlsoFetchesEveryURLAndAnswersAList() async throws {
        let server = try LocalHTTPServer(echo)
        defer { server.stop() }
        var one = SourceConfig(type: "http", url: "http://127.0.0.1:\(server.port)/a", also: ["http://127.0.0.1:\(server.port)/b"])
        let data = try await LiveFetcher().fetch(one)
        XCTAssertEqual(json(String(decoding: data, as: UTF8.self)), json(#"[{"which":"a"},{"which":"b"}]"#))

        one.also = ["http://127.0.0.1:\(server.port)/missing"]
        do {
            _ = try await LiveFetcher().fetch(one)
            XCTFail("a failing URL fails the fetch")
        } catch {
            XCTAssertEqual("\(error)", "HTTP 404 from also[0]")
        }

        let single = try await LiveFetcher().fetch(SourceConfig(type: "http", url: "http://127.0.0.1:\(server.port)/a"))
        XCTAssertEqual(json(String(decoding: single, as: UTF8.self)), json(#"{"which":"a"}"#), "without also: as before")
    }

    func testAJSONBodyTakesSecretsInItsStrings() async throws {
        let server = try LocalHTTPServer(echo)
        defer { server.stop() }
        let definition = #"""
        {"type":"aria2","url":"http://127.0.0.1:\#(server.port)/rpc","auth":"token:{{ $secrets.aria }}"}
        """#
        let pack = try source(definition, secrets: #"{"aria":{"env":"ARIA_TOKEN"}}"#)
        let store = SecretStore(["aria": SecretConfig(env: "ARIA_TOKEN")], environment: ["ARIA_TOKEN": "s3cret"])
        let resolved = try await store.resolve(pack)
        _ = try await LiveFetcher().fetch(resolved)
        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.contentType, "application/json")
        let calls = try XCTUnwrap(json(sent.body).arrayValue)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].objectValue?["params"]?.arrayValue?.first, .string("token:s3cret"))
        XCTAssertEqual(calls[1].objectValue?["params"]?.arrayValue?.first, .string("token:s3cret"), "the secret is in every call")
    }

    // MARK: Widgets

    private func render(_ sample: String, data: Bool = true) throws -> String {
        let directory = SampleTests.directory + "/" + sample
        var arguments = ["--config", directory + "/config.json", "--at", "2026-09-27T17:03:22Z", "--format", "text"]
        if data { arguments += ["--data", directory + "/data"] } else { arguments += ["--data", try makeTemporaryDirectory().path] }
        let output = RenderCommands.render(arguments, platform: SourcePlatform(), client: { _, _ in throw IPCError.notRunning(path: "") },
                                           cache: SnapshotCache(directory: try makeTemporaryDirectory().path))
        XCTAssertEqual(output.status, 0, output.stderr)
        return output.stdout
    }

    /// `widget` (and `sources`) drawn from `files` (an inline source's is named after its type), with no diagnostics.
    private func draw(_ widget: String, sources: String = "{}", files: [String: String]) throws -> String {
        let directory = try makeTemporaryDirectory()
        let config = directory.appendingPathComponent("config.json")
        try Data(#"{"version":1,"sources":\#(sources),"widgets":{"w":\#(widget)},"views":{"main":{"children":["w"]}}}"#.utf8).write(to: config)
        for (name, content) in files { try Data(content.utf8).write(to: directory.appendingPathComponent(name)) }
        let output = RenderCommands.render(
            ["--config", config.path, "--data", directory.path, "--at", "2026-09-27T17:03:22Z", "--format", "tree", "--strict"],
            platform: SourcePlatform(), client: { _, _ in throw IPCError.notRunning(path: "") },
            cache: SnapshotCache(directory: try makeTemporaryDirectory().path))
        XCTAssertEqual(output.status, 0, output.stdout + output.stderr)
        return output.stdout
    }

    private func assertDrawn(_ picture: String, _ expected: [String], not unexpected: [String] = [], line: UInt = #line) {
        for text in expected { XCTAssertTrue(picture.contains(text), "\(text)\n\(picture)", line: line) }
        for text in unexpected { XCTAssertFalse(picture.contains(text), "\(text)\n\(picture)", line: line) }
    }

    // Podman 5.3: `stopped` is an exited container it has not cleaned up yet. 130 and 143 are SIGINT and SIGTERM.
    func testAContainerEndedByAStopSignalHasNotFailed() throws {
        func podman(_ state: String, _ code: Int) -> String {
            #"[{"Names":["job"],"Image":"a","State":"\#(state)","Status":"Exited (\#(code)) 3 minutes ago","ExitCode":\#(code)}]"#
        }
        for (state, code, color) in [("stopped", 1, "bad"), ("stopped", 0, "subtle"), ("exited", 143, "subtle"),
                                     ("exited", 130, "subtle"), ("exited", 137, "bad")] {
            let picture = try draw(#"{"type":"containers","program":"podman","stats":false}"#, files: ["command.txt": podman(state, code)])
            let badge = picture.components(separatedBy: "\n").first { $0.contains("1 exited") } ?? ""
            let row = picture.components(separatedBy: "\n").first { $0.contains("exited (\(code)) 3m ago") } ?? ""
            XCTAssertTrue(badge.contains("color=\(color)") && row.contains("color=\(color)"), "\(state) \(code)\n\(picture)")
        }
    }

    // Tailscale 1.80: a device without MagicDNS has an empty DNSName, an iPhone's HostName is "localhost",
    // and the Mullvad add-on's servers are peers.
    /// The names' columns are wide enough for the names they fit.
    func testNameColumnsFitTheirNames() throws {
        let name = String(repeating: "n", count: 35)
        let containers = try draw(#"{"type": "containers", "stats": false}"#,
                                  files: ["command.txt": #"{"Names":"\#(name)","State":"running","Status":"Up 2 hours"}"#])
        XCTAssertTrue(containers.contains("text \"\(name)\"") && containers.contains("w=280"), containers)
        let services = #"{"services": [{"name": "WWW MAMMOTH", "state": "up", "bars": []}]}"#
        let monitors = try draw(#"{"type": "uptimeMonitors", "source": "s"}"#, sources: #"{"s": {"type": "file", "path": "/s"}}"#,
                                files: ["s.json": services])
        XCTAssertTrue(monitors.contains("minW=88") || monitors.contains("minWidth=88"), monitors)
    }

    func testTailnetDevicesWithoutADNSNameAndHiddenPeers() throws {
        func peer(_ host: String, _ ip: String, dns: String = "", _ more: String = "") -> String {
            #"{"HostName":"\#(host)","DNSName":"\#(dns)","TailscaleIPs":["\#(ip)"],"Online":true\#(more)}"#
        }
        let status = #"""
        {"BackendState":"Running","Self":\#(peer("me", "100.64.0.1")),"Peer":{
          "a":\#(peer("localhost", "100.64.0.2")),"b":\#(peer("localhost", "100.64.0.3")),
          "c":\#(peer("al-tia", "100.64.0.4", dns: "al-tia-wg-001.mullvad.ts.net.", #","ExitNodeOption":true"#)),
          "d":\#(peer("se-sto", "100.64.0.5", dns: "se-sto-wg-001.mullvad.ts.net.", #","ExitNodeOption":true,"ExitNode":true"#)),
          "e":\#(peer("guest", "100.64.0.6", dns: "guest.other.ts.net.", #","ShareeNode":true"#))}}
        """#
        let picture = try draw(#"{"type":"tailnet"}"#, files: ["command.json": status])
        assertDrawn(picture, [#""me""#, #""localhost""#, "100.64.0.2", "100.64.0.3", "se-sto-wg-001", "exit node in use"],
                    not: ["al-tia", "guest"])
    }

    func testTailnetSaysWhyItIsNotRunning() throws {
        for (state, text) in ["Stopped": "Tailscale is stopped", "Starting": "Tailscale is starting", "NeedsLogin": "Tailscale is logged out",
                              "NeedsMachineAuth": "This device is waiting for approval", "NoState": "Tailscale is not running"] {
            let picture = try draw(#"{"type":"tailnet"}"#, files: ["command.json": #"{"BackendState":"\#(state)","Self":{}}"#])
            assertDrawn(picture, ["\"\(text)\""])
        }
    }

    private let kuma = #"{"status":{"type":"uptimeKuma","url":"https://s.example","slug":"x"}}"#

    // Uptime Kuma 2.1 sends the pinned notices as `incidents`, the newest first; a monitor without beats has uptime 0.
    func testKuma21NoticeAndAMonitorWithoutBeats() throws {
        let both = #"""
        [{"publicGroupList":[{"monitorList":[{"id":7,"name":"New"}]}],
          "incidents":[{"title":"Maintenance tonight","createdDate":"2026-09-27 10:00:00"},{"title":"Older","createdDate":"2026-09-20 10:00:00"}]},
         {"heartbeatList":{"7":[]},"uptimeList":{"7_24":0}}]
        """#
        let picture = try draw(#"{"type":"uptimeMonitors","source":"status"}"#, sources: kuma, files: ["status.json": both])
        assertDrawn(picture, ["Maintenance tonight", "size=7 color=dim", "last 45 checks"], not: ["Older", "0.00%"])
    }

    func testAnOngoingOutageHidesALaterBlip() throws {
        let both = #"""
        [{"publicGroupList":[{"monitorList":[{"id":1,"name":"Mail"},{"id":2,"name":"Website"}]}],"incident":null},
         {"heartbeatList":{
           "1":[{"status":1,"time":"2026-09-27 16:00:00"},{"status":0,"time":"2026-09-27 16:10:00"},{"status":0,"time":"2026-09-27 16:20:00"}],
           "2":[{"status":1,"time":"2026-09-27 16:00:00"},{"status":0,"time":"2026-09-27 16:15:00"},{"status":1,"time":"2026-09-27 16:20:00"}]},
          "uptimeList":{}}]
        """#
        let picture = try draw(#"{"type":"uptimeMonitors","source":"status"}"#, sources: kuma, files: ["status.json": both])
        assertDrawn(picture, ["Mail: down 20 min, "], not: ["Website: down"])
    }

    // Healthchecks API v3: `next_ping` is null once a check is marked down, and `last_ping` too if it only ever sent /start.
    func testADownHealthcheckGetsTheIncidentLine() throws {
        let source = #"{"hc":{"type":"healthchecks","key":"k"}}"#
        let late = #"{"name":"late","status":"grace","grace":3600,"last_ping":"2026-09-26T16:00:00+00:00","next_ping":"2026-09-27T16:00:00+00:00"}"#
        for (last, line) in [(#""2026-09-26T03:00:00+00:00""#, "\"nightly: down since "), ("null", #""nightly: down""#)] {
            let checks = #"{"checks":[{"name":"nightly","status":"down","grace":3600,"last_ping":\#(last),"next_ping":null},\#(late)]}"#
            let picture = try draw(#"{"type":"uptimeMonitors","source":"hc"}"#, sources: source, files: ["hc.json": checks])
            assertDrawn(picture, [line], not: ["late: degraded"])
        }
        let justDown = #"{"checks":[{"name":"n","status":"down","grace":3600,"last_ping":null,"next_ping":"2026-09-25T07:00:00+00:00"}]}"#
        let page = try SourceData.value(Data(justDown.utf8), try self.source(#"{"type":"healthchecks","key":"k"}"#)).get().anyJSON
        XCTAssertEqual(number(list(page.objectValue?["services"])[0]["incident"]?.objectValue?["at"]), 1_790_319_600 + 3_600,
                       "due, plus its grace, until the server clears it")
    }

    func testBackupsReadISOTimesAndNeverIgnoreTheLateLimit() throws {
        func backup(_ job: String, _ limit: String = "1d") throws -> String {
            try draw(#"{"type":"backups","expectEvery":"\#(limit)"}"#, files: ["file.json": "[\(job)]"])
        }
        func next(_ value: String) throws -> String {
            try backup(#"{"name":"j","lastRun":"2026-09-27T12:00:00Z","next":"\#(value)"}"#)
        }
        assertDrawn(try next("2026-09-28T02:00:00Z"), ["\"next "], not: ["2026-09-28T"])
        assertDrawn(try next("2026-09-27T02:00:00Z"), ["5h ago"], not: ["2026-09-27T", "\"next "])
        assertDrawn(try next("hourly"), [#""hourly""#])

        let old = #"{"name":"j","lastRun":"2026-09-24T17:03:22Z","expectEvery":"36 hours"}"#
        assertDrawn(try backup(old), ["late by 2d"])
        assertDrawn(try backup(old, "2d"), ["late by 1d"])
        assertDrawn(try backup(old, "1d12h"), ["late by 2d"])
        assertDrawn(try backup(old, "7d"), ["3d ago"], not: ["late by"])
    }

    // aria2 1.37
    func testTwoTransfersWithTheSameFileName() throws {
        func item(_ gid: String, _ path: String) -> String {
            #"{"gid":"\#(gid)","status":"active","totalLength":"100","completedLength":"50","downloadSpeed":"10","uploadSpeed":"0","files":[{"path":"\#(path)","uris":[]}]}"#
        }
        let batch = #"[{"id":"active","result":[\#(item("g1", "/d/e01.mkv")),\#(item("g2", "/x/e01.mkv"))]},{"id":"waiting","result":[]}]"#
        let picture = try draw(#"{"type":"transfers","source":"d"}"#, sources: #"{"d":{"type":"aria2"}}"#, files: ["d.json": batch])
        assertDrawn(picture, ["@g1", "@g2"])
    }

    func testContainersWidget() throws {
        let picture = try render("containers")
        for expected in ["nas", "9 running", "1 exited", "CONTAINER", "jellyfin", "up 12d", "calibre-web", "exited (1) 2h ago",
                         "14%", "1.2G", "820M", "+ 5 more"] {
            XCTAssertTrue(picture.contains(expected), "\(expected)\n\(picture)")
        }
        XCTAssertFalse(picture.contains("grafana"), "limit 5 keeps the failed one and the first four\n\(picture)")
    }

    func testTailnetWidget() throws {
        let picture = try render("tailnet")
        for expected in ["atlas", "this device", "100.99.2.17", "100.101.102.103", "exit node", "subnet", "key expired", "last seen", "idle"] {
            XCTAssertTrue(picture.contains(expected), "\(expected)\n\(picture)")
        }
    }

    func testUptimeMonitorsWidget() throws {
        let picture = try render("uptimeMonitors")
        for expected in ["Website", "Mail", "100.00%", "99.40%", "Mail: degraded 45 min,", "last 45 checks"] {
            XCTAssertTrue(picture.contains(expected), "\(expected)\n\(picture)")
        }
    }

    func testBackupsWidget() throws {
        let picture = try render("backups")
        let lines = picture.components(separatedBy: "\n")
        for expected in ["Home to B2", "restic", "failed 26h ago · lock held by pid 4410", "Time Machine", "late by", "Postgres dump"] {
            XCTAssertTrue(picture.contains(expected), "\(expected)\n\(picture)")
        }
        let failed = lines.firstIndex { $0.contains("Photos to nas") } ?? -1
        let fine = lines.firstIndex { $0.contains("Home to B2") } ?? -1
        XCTAssertTrue(failed >= 0 && failed < fine, "failed jobs come first\n\(picture)")
    }

    func testTransfersWidget() throws {
        let picture = try render("transfers")
        for expected in ["ubuntu-26.04-desktop-amd64.iso", "62%", "41M/s", "1m 10s left", "112 / 340 derivations", "done 2 min ago"] {
            XCTAssertTrue(picture.contains(expected), "\(expected)\n\(picture)")
        }
    }

    /// Every preset with only its required parameters, on data: no diagnostics (an optional parameter
    /// that is left out is not an undefined variable).
    func testPresetsWithTheirDefaultsRenderCleanOnData() throws {
        let config = #"""
        {"version": 1,
         "sources": {"status": {"type": "uptimeKuma", "url": "https://s.example", "slug": "x"}, "downloads": {"type": "aria2"}},
         "widgets": {"c": {"type": "containers"}, "t": {"type": "tailnet"}, "m": {"type": "uptimeMonitors", "source": "status"},
                     "b": {"type": "backups"}, "x": {"type": "transfers", "source": "downloads"}},
         "views": {"main": {"children": ["c", "t", "m", "b", "x"]}}}
        """#
        let directory = try makeTemporaryDirectory()
        let path = directory.appendingPathComponent("config.json")
        try Data(config.utf8).write(to: path)
        let data = directory.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        func put(_ fixture: String, as name: String) throws {
            try Fixture.data("labs/\(fixture)").write(to: data.appendingPathComponent(name))
        }
        for (name, source) in ConfigExpansion.expand(json(config)).sources where name.hasPrefix("inline:") {
            switch (source.type, source.argv?.dropFirst().first) {
            case ("command", "ps"?): try put("docker-ps.txt", as: name + ".txt")
            case ("command", "stats"?): try put("docker-stats.txt", as: name + ".txt")
            case ("command", "status"?): try put("tailscale-status.json", as: name + ".json")
            case ("file", _):
                let jobs = try ["home-b2", "photos-nas"].map { try Fixture.data("labs/backups/\($0).json") }
                    .map { try XCTUnwrap(AnyJSON.decode($0)) }
                try Data(AnyJSON.array(jobs).canonicalData()).write(to: data.appendingPathComponent(name + ".json"))
            default: XCTFail("a source nobody expected: \(name) \(source.type)")
            }
        }
        try put("kuma-both.json", as: "status.json")
        try put("aria2-batch.json", as: "downloads.json")
        let output = RenderCommands.render(
            ["--config", path.path, "--data", data.path, "--at", "2026-09-27T17:03:22Z", "--format", "text", "--strict"],
            platform: SourcePlatform(), client: { _, _ in throw IPCError.notRunning(path: "") },
            cache: SnapshotCache(directory: try makeTemporaryDirectory().path))
        XCTAssertEqual(output.status, 0, output.stdout + output.stderr)
        for expected in ["jellyfin", "atlas", "Website", "Home to B2", "ubuntu-26.04-desktop-amd64.iso"] {
            XCTAssertTrue(output.stdout.contains(expected), "\(expected)\n\(output.stdout)")
        }
    }

    func testWidgetsWithoutDataAreHidden() throws {
        for sample in ["containers", "tailnet", "uptimeMonitors", "transfers"] {
            let picture = try render(sample, data: false).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertFalse(picture.contains("CONTAINER") || picture.contains("this device"), "\(sample)\n\(picture)")
            XCTAssertEqual(picture.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count, 0,
                           "\(sample) draws nothing\n\(picture)")
        }
    }

    // MARK: Registration

    func testThePresetsAndPacksAreBuiltIn() {
        let builtins = TemplateRegistry.standard.builtins
        for name in ["containers", "tailnet", "uptimeMonitors", "backups", "transfers"] {
            XCTAssertNotNil(builtins[name]?.widget, name)
            XCTAssertTrue(SampleLibrary.userFacingPresets.contains(name), "\(name) needs a sample")
        }
        for name in ["dockerPs", "dockerStats", "tailscaleStatus", "uptimeKuma", "healthchecks", "aria2"] {
            XCTAssertTrue(builtins[name]?.isSource == true, name)
            XCTAssertFalse(SampleLibrary.userFacingPresets.contains(name), "\(name) is a source, covered by the samples that use it")
        }
    }

    func testAMissingProgramIsListedByCapabilitiesAndTheWidgetStaysHidden() throws {
        let config = #"{"version":1,"widgets":{"c":{"type":"containers","program":"vestal-no-such-docker"}},"views":{"main":{"children":["c"]}}}"#
        let path = try makeTemporaryDirectory().appendingPathComponent("caps.json")
        try Data(config.utf8).write(to: path)
        let host = CapabilitiesCommand.Host(os: "linux", ui: nil, screenshot: .init(false, "no"), hotkey: .init(false, "no"),
                                            platform: SourcePlatform())
        let output = CapabilitiesCommand.run(["--json", "--config", path.path], host: host, environment: ["PATH": "/usr/bin:/bin"],
                                             home: "/nonexistent-home", client: { _, _ in throw IPCError.notRunning(path: "/x") })
        XCTAssertEqual(output.status, 0, output.stderr)
        let report = try XCTUnwrap(json(output.stdout).objectValue)
        XCTAssertEqual(report["missing"], .array([.string("vestal-no-such-docker")]))
        let program = try XCTUnwrap(report["programs"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(program["usedBy"], .array([.string("an inline source of widget \"c\" (containers)")]), "the widget, not the source's hash")
        // And with nothing fetched, nothing is drawn.
        let directory = try makeTemporaryDirectory()
        let picture = RenderCommands.render(["--config", path.path, "--data", directory.path, "--format", "text"],
                                            platform: SourcePlatform(), client: { _, _ in throw IPCError.notRunning(path: "") },
                                            cache: SnapshotCache(directory: try makeTemporaryDirectory().path))
        XCTAssertEqual(picture.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "")
    }

    func testTheProgramsAreListedForCapabilities() throws {
        let config = #"{"version":1,"widgets":{"c":{"type":"containers","program":"podman"},"t":{"type":"tailnet"}},"views":{"main":{"children":["c","t"]}}}"#
        let output = ConfigCommands.checkConfig(["-", "--commands", "--json"], stdin: { Data(config.utf8) })
        XCTAssertEqual(output.status, 0, output.stderr)
        XCTAssertTrue(output.stdout.contains("podman"), output.stdout)
        XCTAssertTrue(output.stdout.contains("tailscale"), output.stdout)
    }
}

/// GET /a and /b answer `{"which": …}`, anything else 404, and POST /rpc
/// echoes its body inside `{"echo": …}`.
@Sendable private func echo(_ request: LocalHTTPServer.Request, _ write: (String) -> Bool) {
    var status = "200 OK"
    var answer = ""
    switch (request.method, request.path) {
    case ("GET", "/a"): answer = #"{"which":"a"}"#
    case ("GET", "/b"): answer = #"{"which":"b"}"#
    case ("POST", "/rpc"): answer = "{\"echo\":" + request.body + "}"
    default: status = "404 Not Found"; answer = "{}"
    }
    _ = write("HTTP/1.1 \(status)\r\nContent-Length: \(answer.utf8.count)\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n" + answer)
}
