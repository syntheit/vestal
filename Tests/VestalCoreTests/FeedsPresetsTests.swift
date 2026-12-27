import Foundation
import VestalCore
import XCTest

/// `headlines`, `cryptoTicker`, `watchlist`, `homeAssistant` and `nowPlaying`,
/// with the source templates they read, against recorded API payloads
/// (Fixtures/feeds: one file per source, named like the source).
final class FeedsPresetsTests: XCTestCase {
    /// 2026-10-08T02:20:00Z: after the recorded session closed (`end` 1791489600).
    static let after: TimeInterval = 1_791_500_000
    /// Five minutes after the last recorded bar: the market is open.
    static let during: TimeInterval = 1_791_489_900

    private func configURL(_ config: [String: Any]) throws -> URL {
        let url = try makeTemporaryDirectory().appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: config).write(to: url)
        return url
    }

    private func config(sources: [String: Any] = [:], widgets: [String: Any], secrets: [String: Any]? = nil) -> [String: Any] {
        var out: [String: Any] = [
            "version": 1, "sources": sources, "widgets": widgets,
            "views": ["main": ["children": widgets.keys.sorted()]],
        ]
        if let secrets { out["secrets"] = secrets }
        return out
    }

    /// The render tree of `config` over the feeds fixtures (or `data`), as text.
    private func tree(_ config: [String: Any], at: TimeInterval = FeedsPresetsTests.after,
                      data: URL = Fixture.url("feeds")) throws -> String {
        let output = RenderCommands.render(
            ["--config", try configURL(config).path, "--data", data.path, "--at", "\(Int(at))", "--format", "tree"],
            platform: SourcePlatform(), client: { _, _ in throw IPCError.notRunning(path: "") },
            cache: SnapshotCache(directory: try makeTemporaryDirectory().path))
        XCTAssertEqual(output.status, 0, output.stderr)
        XCTAssertTrue(output.stdout.contains("diagnostics: 0"), output.stdout)
        return output.stdout
    }

    /// A source's data after its transform, over the fixtures.
    private func sourceData(_ config: [String: Any], _ name: String, at: TimeInterval = FeedsPresetsTests.after) throws -> AnyJSON {
        let path = try configURL(config)
        let loaded = ConfigLoader.load(path: path.path)
        XCTAssertFalse(loaded.hasErrors, "\(loaded.warnings)")
        let model = RenderConfigModel(loaded: loaded)
        let data = RenderSources.load(
            model: model, view: model.defaultView, mode: .fixtures(Fixture.url("feeds").path), platform: SourcePlatform(),
            cache: SnapshotCache(directory: try makeTemporaryDirectory().path), allowCommands: false, allowNetwork: false,
            timeout: 1, now: Date(timeIntervalSince1970: at), needed: [name])
        return try XCTUnwrap(data.data(name)).anyJSON
    }

    /// A data directory with `files`, source name → its data before the transform.
    private func dataDir(_ files: [String: Any]) throws -> URL {
        let dir = try makeTemporaryDirectory()
        for (name, value) in files {
            try JSONSerialization.data(withJSONObject: value).write(to: dir.appendingPathComponent("\(name).json"))
        }
        return dir
    }

    private func rows(_ tree: String, containing text: String) -> [String] {
        tree.components(separatedBy: "\n").filter { $0.contains(text) }
    }

    // MARK: headlines

    func testHeadlinePacksShareOneShape() throws {
        let sources: [String: Any] = [
            "hn": ["type": "hackerNews"], "lobsters": ["type": "lobsters"],
            "rss": ["type": "rssFeed", "url": "https://example.com/feed.xml", "name": "Example"],
        ]
        let cfg = config(sources: sources, widgets: ["h": ["type": "headlines", "source": "hn"]])
        let hn = try XCTUnwrap(try sourceData(cfg, "hn").arrayValue)
        XCTAssertEqual(hn.count, 5)
        for item in hn {
            XCTAssertEqual(Set(item.objectValue.map { Array($0.keys) } ?? []), ["title", "link", "published", "source", "points", "comments"])
            XCTAssertEqual(item.objectValue?["source"], .string("HN"))
        }
        // A story without a link points at its discussion.
        XCTAssertEqual(hn.last?.objectValue?["link"], .string("https://news.ycombinator.com/item?id=1234567"))
        XCTAssertEqual(hn.last?.objectValue?["points"], .int(12))
        XCTAssertEqual(hn.last?.objectValue?["comments"], .int(3))

        let lobsters = try XCTUnwrap(try sourceData(cfg, "lobsters").arrayValue)
        XCTAssertEqual(lobsters.count, 4)
        XCTAssertEqual(lobsters.last?.objectValue?["link"], .string("https://lobste.rs/s/zzzzzz/a_text_post"), "a text post links to its page")
        XCTAssertEqual(lobsters.first?.objectValue?["source"], .string("Lobsters"))
        XCTAssertNotNil(lobsters.first?.objectValue?["published"]?.doubleValue)

        let rss = try XCTUnwrap(try sourceData(cfg, "rss").arrayValue)
        XCTAssertFalse(rss.isEmpty)
        XCTAssertEqual(rss.first?.objectValue?["title"], .string("Show HN: A <tiny> parser"))
        XCTAssertEqual(rss.first?.objectValue?["link"], .string("https://example.com/posts/parser"))
        XCTAssertEqual(rss.first?.objectValue?["source"], .string("Example"))
        XCTAssertEqual(rss.first?.objectValue?["points"], .null)
    }

    func testHeadlinesInterleaveSourcesAndHonourTheLimit() throws {
        let sources: [String: Any] = [
            "hn": ["type": "hackerNews"], "lobsters": ["type": "lobsters"],
            "rss": ["type": "rssFeed", "url": "https://example.com/feed.xml", "name": "Example"],
        ]
        let cfg = config(sources: sources, widgets: ["h": [
            "type": "headlines", "source": "hn", "also": ["lobsters", "rss"], "limit": 6]])
        let out = try tree(cfg)
        let titles = out.components(separatedBy: "\n").filter { $0.contains("main/h/") && $0.contains("text \"") && $0.contains("lines=1") }
        XCTAssertEqual(titles.count, 6, out)
        // Round-robin: first of each source, then the second of each.
        let firstHN = try XCTUnwrap(try sourceData(cfg, "hn").arrayValue?.first?.objectValue?["title"]?.stringValue)
        let firstLobsters = try XCTUnwrap(try sourceData(cfg, "lobsters").arrayValue?.first?.objectValue?["title"]?.stringValue)
        XCTAssertTrue(titles[0].contains(firstHN), titles[0])
        XCTAssertTrue(titles[1].contains(firstLobsters), titles[1])
        XCTAssertTrue(titles[2].contains("Show HN: A &lt;tiny&gt; parser") || titles[2].contains("Show HN: A <tiny> parser"), titles[2])
        // Badges for the sources shown, in name order; a feed row shows its age where points go.
        XCTAssertTrue(out.contains("HN"), out)
        XCTAssertTrue(out.contains("Lobsters") && out.contains("Example"), out)
        XCTAssertTrue(out.contains("updated "), out)
    }

    /// A session over the feeds fixtures with the first render done.
    private func makeSession(_ cfg: [String: Any], data dir: URL = Fixture.url("feeds"),
                         at: TimeInterval = FeedsPresetsTests.after) throws -> (RenderSession, RenderData, Date) {
        let loaded = ConfigLoader.load(path: try configURL(cfg).path)
        XCTAssertFalse(loaded.hasErrors, "\(loaded.warnings)")
        let model = RenderConfigModel(loaded: loaded)
        let session = RenderSession(model: model, view: nil)
        let now = Date(timeIntervalSince1970: at)
        let data = RenderSources.load(
            model: model, view: session.view, mode: .fixtures(dir.path), platform: SourcePlatform(),
            cache: SnapshotCache(directory: try makeTemporaryDirectory().path), allowCommands: false, allowNetwork: false,
            timeout: 1, now: now)
        _ = session.render(data: data, now: now)
        return (session, data, now)
    }

    func testHeadlinesKeysOpenTheLinks() throws {
        let cfg = config(sources: ["hn": ["type": "hackerNews"]], widgets: ["h": ["type": "headlines", "source": "hn", "limit": 3]])
        let (session, data, now) = try makeSession(cfg)
        XCTAssertEqual(session.widgetKeys.count, 3, "one key per row, from the first letters of the titles")
        let first = try XCTUnwrap(try sourceData(cfg, "hn").arrayValue?.first?.objectValue?["link"]?.stringValue)
        let key = try XCTUnwrap(session.widgetKeys.first { $0.value.hasSuffix(first.replacingOccurrences(of: "/", with: "%2F")) }?.key)
        XCTAssertTrue(session.key(key, data: data, now: now).contains(.open(first)))

        let off = config(sources: ["hn": ["type": "hackerNews"]],
                         widgets: ["h": ["type": "headlines", "source": "hn", "limit": 3, "keys": false]])
        XCTAssertEqual(try makeSession(off).0.widgetKeys.count, 0)
    }

    /// The letter before a title is the key that opens it; a letter the config binds keeps its own action.
    func testHeadlinesDrawTheirKeys() throws {
        let titles = ["Rust in the kernel", "Rrr", "Second story"]
        let data = try dataDir(["hn": ["hits": titles.enumerated().map { ["title": $1, "url": "https://a.example/\($0)"] }]])
        var cfg = config(sources: ["hn": ["type": "hackerNews"]], widgets: ["h": ["type": "headlines", "source": "hn"]])
        cfg["keys"] = ["r": ["refresh": "*"]]
        func firstColumn(_ snapshot: RenderSnapshot) -> [String] {
            var texts: [String] = []
            snapshot.root.walk { node in
                if case .text(let text) = node.content, node.id.contains("@https"), node.id.hasSuffix("/0") { texts.append(text.text) }
            }
            return texts
        }
        let (session, loaded, now) = try makeSession(cfg, data: data)
        XCTAssertEqual(firstColumn(session.render(data: loaded, now: now)), ["U", "", "S"], "no letter of Rrr is free")
        XCTAssertEqual(session.binding(for: "u")?.id, "main/h/0/@https:%2F%2Fa.example%2F0")
        XCTAssertEqual(session.binding(for: "r")?.level, "global")
        XCTAssertEqual(session.key("r", data: loaded, now: now), [.refresh(["*"])])

        cfg["widgets"] = ["h": ["type": "headlines", "source": "hn", "keys": false]]
        let (off, _, _) = try makeSession(cfg, data: data)
        XCTAssertEqual(firstColumn(off.render(data: loaded, now: now)), ["1", "2", "3"])
    }

    func testHeadlinesDefaultToHackerNewsAndHideWithoutData() throws {
        let loaded = ConfigLoader.load(path: try configURL(config(widgets: ["h": ["type": "headlines"]])).path)
        XCTAssertFalse(loaded.hasErrors, "\(loaded.warnings)")
        let model = RenderConfigModel(loaded: loaded)
        let urls = model.sources.values.compactMap(\.url)
        XCTAssertTrue(urls.contains { $0.hasPrefix("https://hn.algolia.com/api/v1/search?tags=front_page") }, "\(urls)")
        // No data yet: nothing drawn, no errors.
        let empty = try makeTemporaryDirectory()
        let out = try tree(config(widgets: ["h": ["type": "headlines"]]), data: empty)
        XCTAssertFalse(out.contains("main/h/"), out)
    }

    func testHeadlinesShowTheOtherSourcesWhenTheFirstFails() throws {
        let story: [String: Any] = ["title": "Only here", "url": "https://a.example/x", "created_at": "2026-10-08T00:00:00Z", "score": 5, "comment_count": 1]
        let data = try dataDir(["lobsters": [story]])
        try "HTTP 429".write(to: data.appendingPathComponent("hn.error"), atomically: true, encoding: .utf8)
        let sources = ["hn": ["type": "hackerNews"], "lobsters": ["type": "lobsters"]]
        let out = try tree(config(sources: sources, widgets: ["h": ["type": "headlines", "source": "hn", "also": ["lobsters"]]]), data: data)
        XCTAssertTrue(out.contains("text \"Only here\""), out)
        let alone = try tree(config(sources: sources, widgets: ["h": ["type": "headlines", "source": "hn"]]), data: data)
        XCTAssertFalse(alone.contains("main/h/"), alone)
    }

    /// A story on both sites is listed once, from the first, and the next one takes its place.
    func testHeadlinesDropDuplicates() throws {
        let data = try dataDir([
            "hn": ["hits": [["title": "Shared on HN", "url": "https://a.example/x"], ["title": "Second", "url": "https://a.example/2"]]],
            "lobsters": [["title": "Shared on Lobsters", "url": "https://a.example/x"]],
        ])
        let out = try tree(config(sources: ["hn": ["type": "hackerNews"], "lobsters": ["type": "lobsters"]],
                                  widgets: ["h": ["type": "headlines", "source": "hn", "also": ["lobsters"], "limit": 2]]), data: data)
        XCTAssertTrue(out.contains("text \"Shared on HN\"") && out.contains("text \"Second\""), out)
        XCTAssertFalse(out.contains("Shared on Lobsters"), out)
    }

    // MARK: cryptoTicker

    func testCoingeckoPackKeepsTheOrderAndADay() throws {
        let cfg = config(sources: ["crypto": ["type": "coingecko", "coins": ["solana", "bitcoin", "ethereum"]]],
                         widgets: ["c": ["type": "cryptoTicker", "source": "crypto"]])
        let coins = try XCTUnwrap(try sourceData(cfg, "crypto").arrayValue)
        XCTAssertEqual(coins.compactMap { $0.objectValue?["id"]?.stringValue }, ["solana", "bitcoin", "ethereum"])
        XCTAssertEqual(coins.compactMap { $0.objectValue?["symbol"]?.stringValue }, ["SOL", "BTC", "ETH"])
        for coin in coins {
            XCTAssertEqual(coin.objectValue?["history"]?.arrayValue?.count, 24, "the last 24 hourly prices")
            XCTAssertNotNil(coin.objectValue?["price"]?.doubleValue)
            XCTAssertNotNil(coin.objectValue?["change24h"]?.doubleValue)
        }
        // The URL asks for all the coins at once, the way the transform expects.
        let loaded = ConfigLoader.load(path: try configURL(cfg).path)
        let url = RenderConfigModel(loaded: loaded).sources["crypto"]?.url ?? ""
        XCTAssertTrue(url.contains("ids=solana,bitcoin,ethereum"), url)
        XCTAssertTrue(url.contains("vs_currency=usd") && url.contains("sparkline=true"), url)
    }

    func testCryptoTickerRows() throws {
        let cfg = config(sources: ["crypto": ["type": "coingecko", "coins": ["solana", "bitcoin", "ethereum"]]],
                         widgets: ["c": ["type": "cryptoTicker", "source": "crypto", "limit": 2]])
        let out = try tree(cfg)
        XCTAssertTrue(out.contains("text \"SOL\""), out)
        XCTAssertTrue(out.contains("text \"BTC\""), out)
        XCTAssertFalse(out.contains("text \"ETH\""), "limit")
        XCTAssertEqual(rows(out, containing: "spark points=").count, 2, out)
        // Price is grouped over 1000, with two decimals under it; the change carries its sign and color.
        XCTAssertTrue(out.contains("text \"$109.59\""), out)
        XCTAssertTrue(out.contains("text \"$81,920\""), out)
        XCTAssertTrue(out.contains("text \"-5.8%\"") && out.contains("color=bad"), out)
    }

    private func coin(_ id: String, _ price: Any) -> [String: Any] {
        ["id": id, "symbol": id, "name": id, "current_price": price, "price_change_percentage_24h": 1.0]
    }

    private func price(_ id: String, _ tree: String) -> String? {
        rows(tree, containing: "[main/c/@\(id)/4]").first?.components(separatedBy: "\"")[1]
    }

    func testCryptoTickerLowAndMissingPrices() throws {
        let prices: [(String, Any, String)] = [
            ("shib", 0.00000325, "$0.00000325"), ("cent", 0.0123, "$0.0123"), ("half", 0.5432, "$0.5432"),
            ("zero", 0, "$0.0000"), ("none", NSNull(), "–"), ("one", 1.5, "$1.50"), ("many", 84_000, "$84,000"),
        ]
        let out = try tree(config(sources: ["crypto": ["type": "coingecko"]], widgets: ["c": ["type": "cryptoTicker", "source": "crypto"]]),
                           data: try dataDir(["crypto": prices.map { coin($0.0, $0.1) }]))
        for (id, _, expected) in prices { XCTAssertEqual(price(id, out), expected, id) }
    }

    func testCryptoTickerSignFollowsTheData() throws {
        let data = try dataDir(["crypto": [coin("btc", 84_000)]])
        func shown(_ currency: String, widget: [String: Any] = [:]) throws -> String? {
            price("btc", try tree(config(sources: ["crypto": ["type": "coingecko", "currency": currency]],
                                         widgets: ["c": widget.merging(["type": "cryptoTicker", "source": "crypto"]) { $1 }]), data: data))
        }
        XCTAssertEqual(try shown("eur"), "€84,000")
        XCTAssertEqual(try shown("GBP"), "£84,000")
        XCTAssertEqual(try shown("chf"), "CHF 84,000")
        XCTAssertEqual(try shown("eur", widget: ["currency": "$"]), "$84,000", "the widget's own sign wins")
        XCTAssertEqual(try shown("eur", widget: ["currency": ""]), "84,000")
        // A source of the user's own, without a currency.
        let own: [[String: Any]] = [["id": "btc", "symbol": "BTC", "name": "Bitcoin", "price": 84_000, "change24h": 1, "history": [1, 2]]]
        let out = try tree(config(sources: ["own": ["type": "file", "path": "/nonexistent"]],
                                  widgets: ["c": ["type": "cryptoTicker", "source": "own"]]), data: try dataDir(["own": own]))
        XCTAssertEqual(price("btc", out), "$84,000")
    }

    func testSymbolsAreEscapedInTheURL() throws {
        let cfg = config(sources: ["quotes": ["type": "yahooQuotes", "symbols": ["^GSPC", "EURUSD=X", "M&M.NS"]]],
                         widgets: ["w": ["type": "watchlist", "source": "quotes"]])
        let source = try XCTUnwrap(RenderConfigModel(loaded: ConfigLoader.load(path: try configURL(cfg).path)).sources["quotes"])
        XCTAssertTrue(source.url?.contains("symbols=%5EGSPC,EURUSD%3DX,M%26M.NS&range=1d") == true, source.url ?? "")
    }

    // MARK: watchlist

    func testYahooPackDropsUnknownSymbolsAndComputesTheDay() throws {
        let cfg = config(sources: ["quotes": ["type": "yahooQuotes", "symbols": ["MSFT", "AAPL", "NOPE"]]],
                         widgets: ["w": ["type": "watchlist", "source": "quotes"]])
        let quotes = try XCTUnwrap(try sourceData(cfg, "quotes").arrayValue)
        XCTAssertEqual(quotes.compactMap { $0.objectValue?["symbol"]?.stringValue }, ["MSFT", "AAPL"], "in the order asked, unknown ones left out")
        let msft = try XCTUnwrap(quotes.first?.objectValue)
        let history = try XCTUnwrap(msft["history"]?.arrayValue)
        XCTAssertFalse(history.contains(.null))
        let last = try XCTUnwrap(msft["last"]?.doubleValue)
        XCTAssertEqual(last, history.last?.doubleValue)
        let previous = try XCTUnwrap(msft["previousClose"]?.doubleValue)
        XCTAssertEqual(try XCTUnwrap(msft["change"]?.doubleValue), (last - previous) / previous * 100, accuracy: 1e-9)
        XCTAssertEqual(msft["time"], .int(1_791_489_600))
    }

    func testWatchlistShowsTheMarketState() throws {
        let cfg = config(sources: ["quotes": ["type": "yahooQuotes", "symbols": ["MSFT", "AAPL"]]],
                         widgets: ["w": ["type": "watchlist", "source": "quotes"]])
        let closed = try tree(cfg, at: Self.after)
        XCTAssertTrue(closed.contains("market closed"), closed)
        XCTAssertTrue(closed.contains("text \"MSFT\"") && closed.contains("text \"AAPL\""), closed)
        XCTAssertEqual(rows(closed, containing: "spark points=").count, 2)
        XCTAssertTrue(closed.contains("text \"SYMBOL\"") || closed.contains("Symbol"), closed)
        let open = try tree(cfg, at: Self.during)
        XCTAssertTrue(open.contains("market open"), open)
        // Without the header row.
        let bare = config(sources: ["quotes": ["type": "yahooQuotes", "symbols": ["MSFT"]]],
                          widgets: ["w": ["type": "watchlist", "source": "quotes", "header": false]])
        XCTAssertFalse(try tree(bare).contains("LAST"))
    }

    /// Yahoo's `end` is the end of the period: hours ahead for a coin or a currency.
    func testWatchlistTimesAreNeverInTheFuture() throws {
        let now = Int(Self.after)
        func quote(last: Int?, end: Int) -> [String: Any] {
            var out: [String: Any] = ["close": [10, 11], "chartPreviousClose": 10, "end": end]
            if let last { out["timestamp"] = [last - 300, last] }
            return out
        }
        func market(_ quotes: [String: Any]) throws -> String {
            let cfg = config(sources: ["quotes": ["type": "yahooQuotes", "symbols": quotes.keys.sorted()]],
                             widgets: ["w": ["type": "watchlist", "source": "quotes"]])
            return try XCTUnwrap(rows(try tree(cfg, data: try dataDir(["quotes": quotes])), containing: "last quote").first)
        }
        func clock(_ time: Int) -> String {
            let format = DateFormatter()
            format.dateFormat = "HH:mm"
            return format.string(from: Date(timeIntervalSince1970: TimeInterval(time)))
        }
        let stock = quote(last: now - 36_000, end: now - 36_000)
        let coin = quote(last: now - 600, end: now + 60_000)

        let mixed = try market(["AAPL": stock, "BTC-USD": coin])
        XCTAssertTrue(mixed.contains("some markets open · last quote \(clock(now - 600))"), mixed)
        let open = try market(["BTC-USD": coin])
        XCTAssertTrue(open.contains("\"market open · last quote \(clock(now - 600))"), open)
        let closed = try market(["AAPL": stock])
        XCTAssertTrue(closed.contains("market closed · last quote \(clock(now - 36_000))"), closed)
        // Delayed by 15 minutes and fetched 5 minutes ago is still open.
        let delayed = try market(["AAPL": quote(last: now - 1500, end: now + 3600)])
        XCTAssertTrue(delayed.contains("market open"), delayed)
        // Without timestamps the end of the period counts, up to now.
        let bare = try market(["BTC-USD": quote(last: nil, end: now + 60_000)])
        XCTAssertTrue(bare.contains("market open · last quote \(clock(now))"), bare)
    }

    // MARK: homeAssistant

    private var haEntities: [[String: Any]] {
        [
            ["id": "sensor.living_room_temperature", "attribute": "humidity", "attributeUnit": "%", "attributeLabel": "humidity",
             "thresholds": [[0, "cyan"], [18, "text"], [26, "warn"]]],
            ["id": "sensor.solar_power", "attribute": "export", "attributeUnit": " kW", "attributeLabel": "exporting"],
            ["id": "lock.front_door", "since": true],
            ["id": "sensor.washer_remaining", "icon": "drop", "color": "accent", "attribute": "cycle"],
            ["id": "sensor.lights_on", "label": "Lights on", "thresholds": [[0, "text"], [1, "warn"]]],
            ["id": "sensor.missing", "label": "Gone"],
        ]
    }

    func testHomeAssistantPackKeepsOnlyTheEntitiesAsked() throws {
        let cfg = config(sources: ["ha": ["type": "haStates", "url": "http://homeassistant.local:8123",
                                          "entities": ["lock.front_door", ["id": "sensor.solar_power"]]]],
                         widgets: ["x": ["type": "text", "text": ""]])
        let states = try XCTUnwrap(try sourceData(cfg, "ha").objectValue)
        XCTAssertEqual(Set(states.keys), ["lock.front_door", "sensor.solar_power"])
        XCTAssertEqual(states["lock.front_door"]?.objectValue?["state"], .string("locked"))
        XCTAssertNotNil(states["lock.front_door"]?.objectValue?["lastChanged"]?.doubleValue)
        // The token: the Authorization header names the secret.
        let loaded = ConfigLoader.load(path: try configURL(cfg).path)
        let headers = RenderConfigModel(loaded: loaded).sources["ha"]?.headers ?? [:]
        XCTAssertEqual(headers["Authorization"], "Bearer {{ $secrets.homeAssistant }}")
        XCTAssertEqual(RenderConfigModel(loaded: loaded).sources["ha"]?.url, "http://homeassistant.local:8123/api/states")
    }

    func testHomeAssistantTiles() throws {
        let cfg = config(sources: ["ha": ["type": "haStates", "url": "http://homeassistant.local:8123"]],
                         widgets: ["home": ["type": "homeAssistant", "source": "ha", "columns": 3, "entities": haEntities]])
        let out = try tree(cfg)
        XCTAssertTrue(out.contains("grid columns=3"), out)
        // State with its unit, rounded; the unit spaced unless it is ° or %.
        XCTAssertTrue(out.contains("text \"21.4°\""), out)
        XCTAssertTrue(out.contains("text \"2.8 kW\""), out)
        XCTAssertTrue(out.contains("text \"12 min\""), out)
        XCTAssertTrue(out.contains("text \"Locked\" size=17 color=good"), out)
        // Second lines: an attribute with its unit and label, "since" the last change.
        XCTAssertTrue(out.contains("\"48% humidity\""), out)
        XCTAssertTrue(out.contains("\"1.1 kW exporting\""), out)
        XCTAssertTrue(out.contains("\"since "), out)
        XCTAssertTrue(out.contains("\"rinse\""), out)
        // Colors: thresholds step the number, `color` wins, a missing entity is dim.
        XCTAssertTrue(out.contains("text \"3\" size=17 color=warn"), out)
        XCTAssertTrue(out.contains("text \"12 min\" size=17 color=accent"), out)
        XCTAssertTrue(out.contains("text \"–\" size=17 color=dim"), out)
        XCTAssertTrue(out.contains("text \"Gone\""), out)
        // Icons: given, then by device class, then by domain.
        XCTAssertTrue(out.contains("icon thermometer"), out)
        XCTAssertTrue(out.contains("icon lightning"), out)
        XCTAssertTrue(out.contains("icon lock"), out)
        XCTAssertTrue(out.contains("icon drop"), out)
    }

    /// The state line (its text, then its size and color) of each entity's tile.
    private func tiles(_ states: [(String, String, [String: Any])], entities: [String: [String: Any]] = [:], widget: [String: Any] = [:],
                       changed: String = "2026-10-08T00:00:00Z") throws -> (String) -> String {
        let data = try dataDir(["ha": states.map { ["entity_id": $0.0, "state": $0.1, "attributes": $0.2, "last_changed": changed] as [String: Any] }])
        let list = states.map { (entities[$0.0] ?? [:]).merging(["id": $0.0]) { $1 } }
        let out = try tree(config(sources: ["ha": ["type": "haStates", "url": "http://homeassistant.local:8123"]],
                                  widgets: ["home": widget.merging(["type": "homeAssistant", "source": "ha", "entities": list]) { $1 }]), data: data)
        return { id in self.rows(out, containing: "[main/home/@\(id)/").filter { !$0.contains("/0") }.joined(separator: "\n") }
    }

    func testHomeAssistantUnavailableHasNoUnit() throws {
        let tile = try tiles([
            ("sensor.a", "unavailable", ["unit_of_measurement": "°C"]), ("sensor.b", "unknown", ["unit_of_measurement": "W"]),
            ("sensor.c", "unavailable", [:]), ("sensor.d", "rinse", [:]),
        ], entities: ["sensor.b": ["unit": "kW"], "sensor.c": ["unit": "min"], "sensor.d": ["unit": "cycle"]])
        XCTAssertTrue(tile("sensor.a").contains("\"Unavailable\""), tile("sensor.a"))
        XCTAssertTrue(tile("sensor.b").contains("\"Unknown\""), tile("sensor.b"))
        XCTAssertTrue(tile("sensor.c").contains("\"Unavailable\""), tile("sensor.c"))
        XCTAssertTrue(tile("sensor.d").contains("\"Rinse cycle\""), "an entity's own unit: " + tile("sensor.d"))
    }

    func testHomeAssistantBinarySensorsReadAsWords() throws {
        let cases: [(String, String, String, String)] = [
            ("door", "on", "Open", " color=warn"), ("window", "off", "Closed", " color=good"),
            ("connectivity", "on", "Connected", " color=good"), ("connectivity", "off", "Disconnected", " color=bad"),
            ("lock", "on", "Unlocked", " color=warn"), ("motion", "on", "Detected", " color=warn"), ("motion", "off", "Clear", ""),
            ("battery", "on", "Low", " color=warn"), ("problem", "off", "OK", ""), ("door", "unavailable", "Unavailable", " color=dim"),
            ("smoke", "off", "Off", ""),
        ]
        let states = cases.map { ("binary_sensor.\($0.0)_\($0.1)", $0.1, ["device_class": $0.0]) }
        let tile = try tiles(states)
        for (state, expected) in zip(states, cases) {
            XCTAssertTrue(tile(state.0).contains("text \"\(expected.2)\" size=17\(expected.3) lines=1"), tile(state.0))
        }
    }

    func testHomeAssistantOwnColorsWin() throws {
        let door: [(String, String, [String: Any])] = [("binary_sensor.door", "on", ["device_class": "door"])]
        func color(_ colors: [String: String]? = nil, widget: [String: Any] = [:]) throws -> String {
            try tiles(door, entities: colors.map { ["binary_sensor.door": ["colors": $0]] } ?? [:], widget: widget)("binary_sensor.door")
        }
        for colors in [["on": "bad"], ["open": "bad"], ["on": "bad", "open": "good"]] {
            let tile = try color(colors)
            XCTAssertTrue(tile.contains("text \"Open\" size=17 color=bad"), "\(colors): \(tile)")
        }
        // A `stateColors` written before the words still applies by state.
        let old = try color(widget: ["stateColors": ["on": "accent"]])
        XCTAssertTrue(old.contains("text \"Open\" size=17 color=accent"), old)
        // `OK` is the one word shown in capitals; its key is lower case like the others.
        let problem: [(String, String, [String: Any])] = [("binary_sensor.leak", "off", ["device_class": "problem"])]
        for tile in [try tiles(problem, entities: ["binary_sensor.leak": ["colors": ["ok": "good"]]]),
                     try tiles(problem, widget: ["stateColors": ["ok": "good"]])] {
            XCTAssertTrue(tile("binary_sensor.leak").contains("text \"OK\" size=17 color=good"), tile("binary_sensor.leak"))
        }
    }

    func testHomeAssistantTimes() throws {
        let next: [(String, String, [String: Any])] = [
            ("sensor.next", ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Self.after + 11_000)), ["device_class": "timestamp"]),
            ("sensor.none", "unknown", ["device_class": "timestamp"]),
        ]
        let tile = try tiles(next)
        XCTAssertTrue(tile("sensor.next").contains("\"in 3h\""), tile("sensor.next"))
        XCTAssertTrue(tile("sensor.none").contains("\"Unknown\""), tile("sensor.none"))

        // `since` names the day when it is not today's or last night's, then the date.
        for (days, pattern) in [(0.5, "HH:mm"), (3, "EEE HH:mm"), (10, "d MMM")] {
            let changed = Date(timeIntervalSince1970: Self.after - days * 86_400)
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = pattern
            let tile = try tiles([("lock.door", "locked", [:])], entities: ["lock.door": ["since": true]],
                                 changed: ISO8601DateFormatter().string(from: changed))
            XCTAssertTrue(tile("lock.door").contains("\"since \(format.string(from: changed))\""), "\(days): " + tile("lock.door"))
        }
    }

    func testHomeAssistantDefaultSourceReadsTheSecret() throws {
        let loaded = ConfigLoader.load(path: try configURL(config(widgets: [
            "home": ["type": "homeAssistant", "url": "http://ha.local:8123", "entities": ["light.hall"]]])).path)
        XCTAssertFalse(loaded.hasErrors, "\(loaded.warnings)")
        let source = try XCTUnwrap(RenderConfigModel(loaded: loaded).sources.values.first { $0.url?.hasSuffix("/api/states") == true })
        XCTAssertEqual(source.url, "http://ha.local:8123/api/states")
        XCTAssertEqual(source.headers?["Authorization"], "Bearer {{ $secrets.homeAssistant }}")
    }

    // MARK: nowPlaying

    private func mediaDir(_ media: [String: Any]) throws -> URL {
        let dir = try makeTemporaryDirectory()
        try JSONSerialization.data(withJSONObject: media).write(to: dir.appendingPathComponent("media.json"))
        return dir
    }

    func testNowPlayingShowsTheTrackAndControls() throws {
        let media: [String: Any] = [
            "player": "Spotify", "state": "playing", "title": "Night Swim", "artist": "The Lowlands", "album": "Harbor Lights",
            "artwork": "/nonexistent/cover.png", "position": 108.0, "duration": 256.0, "players": ["Spotify"],
        ]
        let out = try tree(config(widgets: ["np": ["type": "nowPlaying"]]), data: try mediaDir(media))
        XCTAssertTrue(out.contains("image"), out)
        XCTAssertTrue(out.contains("text \"Night Swim\""), out)
        XCTAssertTrue(out.contains("text \"The Lowlands — Harbor Lights\""), out)
        XCTAssertTrue(out.contains("text \"1:48\"") && out.contains("text \"4:16\""), out)
        XCTAssertTrue(out.contains("icon skip-back") && out.contains("icon pause") && out.contains("icon skip-forward"), out)
        let (live, data, now) = try makeSession(config(widgets: ["np": ["type": "nowPlaying"]]), data: try mediaDir(media))
        let ids = ["skip-back": "previous", "pause": "playPause", "skip-forward": "next"]
        var seen: [String] = []
        func visit(_ node: RenderNode) {
            if case .icon(let icon) = node.content, let command = ids[icon.name] {
                XCTAssertEqual(live.invoke(node.id, data: data, now: now).count, 1, icon.name)
                if case .media(let name, _)? = live.invoke(node.id, data: data, now: now).first { XCTAssertEqual(name, command) }
                seen.append(icon.name)
            }
            node.children.forEach(visit)
        }
        visit(live.render(data: data, now: now).root)
        XCTAssertEqual(Set(seen), Set(ids.keys))
        let paused = try tree(config(widgets: ["np": ["type": "nowPlaying"]]),
                              data: try mediaDir(media.merging(["state": "paused"]) { _, new in new }))
        XCTAssertTrue(paused.contains("icon play"), paused)
    }

    func testNowPlayingWithoutDurationOrArtOrPlayer() throws {
        let stream: [String: Any] = ["player": "firefox", "state": "playing", "title": "Radio", "artist": "", "players": ["firefox"]]
        let out = try tree(config(widgets: ["np": ["type": "nowPlaying"]]), data: try mediaDir(stream))
        XCTAssertTrue(out.contains("text \"Radio\""), out)
        XCTAssertFalse(out.contains("text \"0:00\""), "no progress without a duration")
        let off: [String: Any] = ["state": "off", "title": "", "artist": "", "players": []]
        let hidden = try tree(config(widgets: ["np": ["type": "nowPlaying"]]), data: try mediaDir(off))
        XCTAssertFalse(hidden.contains("main/np/"), hidden)
        let shown = try tree(config(widgets: ["np": ["type": "nowPlaying", "hideWhenOff": false]]), data: try mediaDir(off))
        XCTAssertTrue(shown.contains("Nothing playing"), shown)
    }

    func testMediaSourceCarriesTheArtwork() {
        let playing = NowPlaying(title: "T", artist: "A", state: "playing", album: "B", position: 1, duration: 2,
                                 artwork: "https://i.scdn.co/image/abc")
        XCTAssertEqual(MediaSource.shape(MediaReading(player: "Spotify", playing: playing, players: ["Spotify"])).objectValue?["artwork"],
                       .string("https://i.scdn.co/image/abc"))
        let bare = NowPlaying(title: "T", artist: "A", state: "playing")
        XCTAssertEqual(MediaSource.shape(MediaReading(player: "Spotify", playing: bare, players: [])).objectValue?["artwork"], .null)
        XCTAssertEqual(MediaSource.shape(MediaReading(player: nil, playing: .off, players: [])).objectValue?["artwork"], .null)
    }

    func testAppleScriptTrackCarriesTheCover() {
        let sep = MediaScript.separator
        let raw = ["playing", "Song", "Band", "Album", "83.2", "301000", "https://i.scdn.co/image/abc"].joined(separator: String(sep))
        let parsed = MediaScript.parseTrack(raw + "\n", player: "Spotify")
        XCTAssertEqual(parsed.artwork, "https://i.scdn.co/image/abc")
        XCTAssertEqual(parsed.duration, 301)
        // An answer without the field (or an empty one) has no cover.
        let old = ["playing", "Song", "Band", "Album", "83.2", "301"].joined(separator: String(sep))
        XCTAssertNil(MediaScript.parseTrack(old, player: "Music").artwork)
        XCTAssertNil(MediaScript.parseTrack(old + String(sep), player: "Music").artwork)

        let spotify = MediaScript.track(player: "Spotify")
        XCTAssertTrue(spotify.contains("set w to artwork url of t"), spotify)
        XCTAssertFalse(spotify.contains("raw data"), spotify)
        // Music: the picture's bytes go to a file named by the track, once.
        let music = MediaScript.track(player: "Music", artworkDirectory: "/tmp/cache \"x\"/artwork")
        XCTAssertTrue(music.contains("raw data of artwork 1 of t"), music)
        XCTAssertTrue(music.contains("persistent ID of t"), music)
        XCTAssertTrue(music.contains(MediaScript.quoted("/tmp/cache \"x\"/artwork")), "the directory only appears as a literal")
        XCTAssertTrue(music.contains("(POSIX file f) as alias"), "an existing file is not written again")
        XCTAssertTrue(music.hasSuffix("return \"off\""))
        // Music without a directory, and other players, ask for no cover.
        XCTAssertFalse(MediaScript.track(player: "Music").contains("raw data"))
        XCTAssertFalse(MediaScript.track(player: "Doppler", artworkDirectory: "/tmp/a").contains("artwork"))
        // The new field is the last, after the duration.
        XCTAssertTrue(spotify.contains("& sep & d & sep & w"), spotify)
    }

    func testPlayerctlArtwork() {
        let sep = "\u{1F}"
        func read(_ art: String) -> String? {
            LinuxProc.playerctlNowPlaying(["Playing", "T", "A", "B", "256000000", "108000000", art].joined(separator: sep) + "\n").artwork
        }
        XCTAssertEqual(read("file:///home/me/.cache/spotify/My%20Cover.jpeg"), "/home/me/.cache/spotify/My Cover.jpeg")
        XCTAssertEqual(read("file://localhost/tmp/c.png"), "/tmp/c.png")
        XCTAssertEqual(read("https://i.scdn.co/image/abc"), "https://i.scdn.co/image/abc")
        XCTAssertEqual(read("http://example.com/c.jpg"), "http://example.com/c.jpg")
        XCTAssertNil(read(""))
        XCTAssertNil(read("data:image/png;base64,AAAA"), "a data URL is not a file or a fetchable URL")
        XCTAssertNil(read("file://relative/path"))
        // The v0.4 format without the cover field still reads.
        let old = LinuxProc.playerctlNowPlaying(["Playing", "T", "A", "B", "256000000", "108000000"].joined(separator: sep))
        XCTAssertNil(old.artwork)
        XCTAssertEqual(old.duration, 256)
        XCTAssertTrue(LinuxProc.playerctlFormat.hasSuffix("{{mpris:artUrl}}"))
    }
}

private extension AnyJSON {
    /// A number of either kind as a Double.
    var doubleValue: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .double(let d): return d
        default: return nil
        }
    }
}
