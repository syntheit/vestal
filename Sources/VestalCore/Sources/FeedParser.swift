import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// MARK: - Feed parser
//
// `parse: "feed"`: RSS 2.0 (and RSS 1.0/RDF), Atom 1.0 and JSON Feed 1.x,
// normalized to one shape :
//
//     { "title": …, "url": …, "items": [ { "id", "title", "url", "date",
//       "author", "summary" } ] }
//
// Every item has all six keys; what the feed doesn't say is `null`. `date` is
// epoch seconds. `summary` is plain text (see `plainText`), at most
// `maxSummary` characters. Items keep the feed's order, up to `maxItems`.
//
// XML goes through Foundation's `XMLParser` into a small element tree, with
// namespace processing off: elements are matched by local name ("dc:creator"
// is "creator"), preferring an unprefixed element where two share a local
// name (an RSS `link` next to an `atom:link`). Dates are parsed by hand, not
// with DateFormatter, so the result is the same on every platform and locale.

public enum FeedParser {
    /// The first 500 items.
    public static let maxItems = 500
    /// Longest `summary`, in characters.
    public static let maxSummary = 500

    /// RSS 2.0, Atom 1.0 or JSON Feed 1.1 → the feed shape. Throws SourceError.
    public static func parse(_ data: Data) throws -> AnyJSON {
        var body = data
        if body.starts(with: [0xEF, 0xBB, 0xBF]) { body = Data(body.dropFirst(3)) }
        guard let first = body.first(where: { !isASCIIWhitespace($0) }) else {
            throw SourceError("not a feed: the document is empty")
        }
        switch first {
        case UInt8(ascii: "{"):
            return try parseJSONFeed(body)
        case UInt8(ascii: "<"):
            if looksLikeHTML(body) { throw SourceError("not a feed: got an HTML page") }
            return try parseXML(body)
        default:
            throw SourceError("not a feed: neither XML nor JSON")
        }
    }

    /// HTML → plain text as `summary` uses it (tags stripped, entities decoded, whitespace collapsed); not truncated.
    public static func plainText(_ html: String) -> String {
        collapse(decodeEntities(stripTags(html)))
    }

    // MARK: Shape

    struct Item {
        var id: String?
        var title: String?
        var url: String?
        var date: Int?
        var author: String?
        var summary: String?

        var json: AnyJSON {
            .object([
                "id": id.map(AnyJSON.string) ?? .null,
                "title": title.map(AnyJSON.string) ?? .null,
                "url": url.map(AnyJSON.string) ?? .null,
                "date": date.map(AnyJSON.int) ?? .null,
                "author": author.map(AnyJSON.string) ?? .null,
                "summary": summary.map(AnyJSON.string) ?? .null,
            ])
        }
    }

    static func feed(title: String?, url: String?, items: [Item]) -> AnyJSON {
        .object([
            "title": title.map(AnyJSON.string) ?? .null,
            "url": url.map(AnyJSON.string) ?? .null,
            "items": .array(items.prefix(maxItems).map(\.json)),
        ])
    }

    /// Plain text cut to `maxSummary` characters, ending in "…" when cut;
    /// nil when empty.
    static func summary(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        guard text.count > maxSummary else { return text }
        var cut = String(text.prefix(maxSummary - 1))
        while cut.last?.isWhitespace == true { cut.removeLast() }
        return cut + "…"
    }

    /// `summary(plainText(html))`, without converting all of a long article:
    /// its start is enough, unless that is mostly markup or entities.
    static func summary(html: String) -> String? {
        let limit = 8000
        let start = stripTags(html, limit: limit)
        let text = collapse(decodeEntities(start))
        // Cut short, the last 32 characters may be half an entity.
        if start.unicodeScalars.count >= limit, text.count <= maxSummary + 32 { return summary(plainText(html)) }
        return summary(text)
    }

    /// Nil for a missing or blank string, else the string trimmed.
    static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    // MARK: JSON Feed

    static func parseJSONFeed(_ data: Data) throws -> AnyJSON {
        guard case .success(let json) = AnyJSON.parse(data), let root = json.objectValue else {
            throw SourceError("not a feed: malformed JSON")
        }
        let version = root["version"]?.stringValue ?? ""
        guard version.contains("jsonfeed.org") || root["items"]?.arrayValue != nil else {
            throw SourceError("not a feed: JSON without a JSON Feed \"version\" or \"items\"")
        }

        func string(_ value: AnyJSON?) -> String? {
            switch value {
            case .string(let s)?: return s
            case .int(let i)?: return String(i)
            case .double(let d)?: return d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(d)
            default: return nil
            }
        }
        func authorName(_ object: [String: AnyJSON]) -> String? {
            if let first = object["authors"]?.arrayValue?.first?.objectValue,
               let name = nonEmpty(first["name"]?.stringValue) {
                return name
            }
            return nonEmpty(object["author"]?.objectValue?["name"]?.stringValue)
        }

        let feedAuthor = authorName(root)
        var items: [Item] = []
        for value in (root["items"]?.arrayValue ?? []).prefix(maxItems) {
            guard let entry = value.objectValue else { continue }
            var item = Item()
            item.url = nonEmpty(entry["url"]?.stringValue) ?? nonEmpty(entry["external_url"]?.stringValue)
            item.id = nonEmpty(string(entry["id"])) ?? item.url
            item.title = (entry["title"]?.stringValue).map(collapse)
            item.date = (entry["date_published"]?.stringValue).flatMap(FeedDate.rfc3339)
                ?? (entry["date_modified"]?.stringValue).flatMap(FeedDate.rfc3339)
            item.author = authorName(entry) ?? feedAuthor
            if let text = nonEmpty(entry["summary"]?.stringValue) ?? nonEmpty(entry["content_text"]?.stringValue) {
                item.summary = summary(collapse(text))
            } else if let html = entry["content_html"]?.stringValue {
                item.summary = summary(html: html)
            }
            items.append(item)
        }
        return feed(title: (root["title"]?.stringValue).map(collapse),
                    url: nonEmpty(root["home_page_url"]?.stringValue),
                    items: items)
    }

    // MARK: XML

    static func parseXML(_ data: Data) throws -> AnyJSON {
        let builder = TreeBuilder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        let ok = parser.parse()
        if let problem = builder.rejected { throw SourceError("not a feed: \(problem)") }
        guard ok, let root = builder.root else {
            throw SourceError("not a feed: malformed XML (line \(parser.lineNumber))")
        }
        switch root.local {
        case "rss": return rss(root)
        case "RDF": return rdf(root)
        default: return atom(root)
        }
    }

    /// RSS 0.9x and 2.0: `rss > channel > item`.
    static func rss(_ root: Element) -> AnyJSON {
        let channel = root.child("channel") ?? root
        return rss(channel, items: channel.children("item"), base: base(of: channel, in: base(of: root, in: nil)))
    }

    /// RSS 1.0: `rdf:RDF > channel` and `rdf:RDF > item`, siblings.
    static func rdf(_ root: Element) -> AnyJSON {
        rss(root.child("channel"), items: root.children("item"), base: base(of: root, in: nil))
    }

    private static func rss(_ channel: Element?, items: [Element], base: URL?) -> AnyJSON {
        let url = resolve(channel?.linkText, against: base)
        let itemBase = base ?? absolute(url)
        return feed(title: channel?.rssTitle, url: url,
                    items: items.prefix(maxItems).map { rssItem($0, base: Self.base(of: $0, in: itemBase)) })
    }

    static func rssItem(_ element: Element, base: URL?) -> Item {
        var item = Item()
        item.title = element.rssTitle
        item.url = resolve(element.linkText, against: base) ?? element.permalink
        item.id = nonEmpty(element.child("guid")?.text) ?? nonEmpty(element.attribute("about")) ?? item.url
        item.date = (element.child("pubDate")?.text).flatMap(FeedDate.rfc822)
            ?? (element.child("date")?.text).flatMap(FeedDate.rfc3339)
        item.author = nonEmpty(element.child("author")?.text) ?? nonEmpty(element.child("creator")?.text)
        if let description = nonEmpty(element.child("description")?.text) ?? nonEmpty(element.child("encoded")?.text) {
            item.summary = summary(html: description)
        }
        return item
    }

    /// Atom 1.0: `feed > entry`. An entry without its own author inherits
    /// the feed's (RFC 4287 4.2.1).
    static func atom(_ root: Element) -> AnyJSON {
        let feedAuthor = nonEmpty(root.child("author")?.child("name")?.text)
        let feedBase = base(of: root, in: nil)
        let url = resolve(root.alternateHref, against: feedBase)
        let itemBase = feedBase ?? absolute(url)
        let items = root.children("entry").prefix(maxItems).map { entry -> Item in
            var item = Item()
            item.title = entry.child("title").map(atomText)
            item.url = resolve(entry.alternateHref, against: base(of: entry, in: itemBase))
            item.id = nonEmpty(entry.child("id")?.text) ?? item.url
            item.date = (entry.child("published")?.text).flatMap(FeedDate.rfc3339)
                ?? (entry.child("updated")?.text).flatMap(FeedDate.rfc3339)
            item.author = nonEmpty(entry.child("author")?.child("name")?.text) ?? feedAuthor
            item.summary = entry.child("summary").flatMap(atomSummary) ?? entry.child("content").flatMap(atomSummary)
            return item
        }
        return feed(title: root.child("title").map(atomText), url: url, items: Array(items))
    }

    // MARK: Relative links

    /// What the links in `element` are relative to: its `xml:base`, which
    /// may itself be relative to `outer`, else `outer`.
    static func base(of element: Element, in outer: URL?) -> URL? {
        absolute(resolve(nonEmpty(element.attribute("base")), against: outer)) ?? outer
    }

    /// `link` with a scheme: as it is if it has one or there is no `base`.
    static func resolve(_ link: String?, against base: URL?) -> String? {
        guard let link, let base, absolute(link) == nil else { return link }
        return URL(string: link, relativeTo: base)?.absoluteString ?? link
    }

    static func absolute(_ link: String?) -> URL? {
        link.flatMap { URL(string: $0) }.flatMap { $0.scheme == nil ? nil : $0 }
    }

    /// An Atom text construct as plain text, by its `type`: `text` (the
    /// default), `html` (escaped markup) or `xhtml` (inline elements).
    static func atomText(_ element: Element) -> String {
        atomHTML(element).map(plainText) ?? collapse(element.text)
    }

    static func atomSummary(_ element: Element) -> String? {
        atomHTML(element).map(summary(html:)) ?? summary(collapse(element.text))
    }

    private static func atomHTML(_ element: Element) -> String? {
        switch element.attribute("type")?.lowercased() {
        case "html", "text/html": return element.text
        case "xhtml", "application/xhtml+xml": return element.markup
        default: return nil
        }
    }

    static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// An HTML page rather than XML: `<!doctype html` or `<html` before any
    /// other element, ignoring case.
    static func looksLikeHTML(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(1024), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return head.hasPrefix("<!doctype html") || head.hasPrefix("<html")
    }

    // MARK: XML tree

    /// An element with its attributes and content, names as written in the
    /// document ("dc:creator").
    final class Element {
        enum Node {
            case element(Element)
            case text(String)
        }

        let name: String
        let attributes: [String: String]
        var nodes: [Node] = []

        init(name: String, attributes: [String: String]) {
            self.name = name
            self.attributes = attributes
        }

        /// The name without its prefix.
        var local: String { Self.localName(name) }

        var isPrefixed: Bool { name.contains(":") }

        static func localName(_ name: String) -> String {
            guard let colon = name.lastIndex(of: ":") else { return name }
            return String(name[name.index(after: colon)...])
        }

        /// Child elements with local name `local`, in order.
        func children(_ local: String) -> [Element] {
            nodes.compactMap {
                if case .element(let e) = $0, e.local == local { return e }
                return nil
            }
        }

        /// The first unprefixed child named `local`, else the first prefixed one.
        func child(_ local: String) -> Element? {
            let all = children(local)
            return all.first(where: { !$0.isPrefixed }) ?? all.first
        }

        /// An attribute by local name.
        func attribute(_ local: String) -> String? {
            if let value = attributes[local] { return value }
            return attributes.first(where: { Self.localName($0.key) == local })?.value
        }

        /// All text inside, CDATA included, untrimmed.
        var text: String {
            var out = ""
            appendText(to: &out)
            return out
        }

        private func appendText(to out: inout String) {
            for node in nodes {
                switch node {
                case .text(let s): out += s
                case .element(let e): e.appendText(to: &out)
                }
            }
        }

        /// The content re-serialized as markup, for Atom `xhtml` text.
        var markup: String {
            var out = ""
            for node in nodes {
                switch node {
                case .text(let s):
                    out += s.replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                case .element(let e):
                    out += "<\(e.local)>\(e.markup)</\(e.local)>"
                }
            }
            return out
        }

        /// An RSS `title`. Its entities are often escaped twice, or in CDATA;
        /// a "<" in it is text.
        var rssTitle: String? {
            child("title").map { FeedParser.collapse(FeedParser.decodeEntities($0.text)) }
        }

        /// An RSS `guid` that is the item's address, as it is unless it says
        /// otherwise.
        var permalink: String? {
            guard let guid = child("guid"), guid.attribute("isPermaLink")?.lowercased() != "false",
                  let text = FeedParser.nonEmpty(guid.text),
                  text.hasPrefix("http://") || text.hasPrefix("https://") else { return nil }
            return text
        }

        /// RSS `link`: the first one with text, which skips an `atom:link`.
        var linkText: String? {
            let links = children("link")
            for link in links.filter({ !$0.isPrefixed }) + links.filter(\.isPrefixed) {
                if let url = FeedParser.nonEmpty(link.text) { return url }
            }
            return nil
        }

        /// Atom `link`: the first `rel="alternate"` or rel-less `href`.
        var alternateHref: String? {
            for link in children("link") {
                let rel = link.attribute("rel") ?? "alternate"
                if rel == "alternate", let href = FeedParser.nonEmpty(link.attribute("href")) { return href }
            }
            return nil
        }
    }

    /// Builds the element tree. Rejects the document at its root element
    /// unless that is `rss`, `feed` or `rdf:RDF`, and when elements nest
    /// deeper than 256: walking or freeing the tree recurses.
    final class TreeBuilder: NSObject, XMLParserDelegate {
        var root: Element?
        var rejected: String?
        private var stack: [Element] = []
        /// Text since the last tag. libxml2 hands it over in many small
        /// pieces (one per entity reference), so it is joined here once.
        private var pending = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            flush()
            guard stack.count < 256 else {
                rejected = "elements nest too deeply"
                parser.abortParsing()
                return
            }
            let element = Element(name: elementName, attributes: attributeDict)
            if let parent = stack.last {
                parent.nodes.append(.element(element))
            } else if root == nil {
                guard ["rss", "feed", "RDF"].contains(element.local) else {
                    rejected = "the root element is <\(elementName)>, not <rss>, <feed> or <rdf:RDF>"
                    parser.abortParsing()
                    return
                }
                root = element
            }
            stack.append(element)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            flush()
            _ = stack.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            pending += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            pending += String(decoding: CDATABlock, as: UTF8.self)
        }

        private func flush() {
            guard !pending.isEmpty else { return }
            stack.last?.nodes.append(.text(pending))
            pending = ""
        }
    }

    // MARK: HTML to text

    /// Elements that break a line, so their tags become a space: "<p>a</p><p>b</p>"
    /// reads "a b", while "<b>a</b>b" stays "ab".
    static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "br", "dd", "div", "dl", "dt", "figcaption",
        "figure", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "img", "li", "main",
        "nav", "ol", "p", "pre", "section", "table", "td", "th", "tr", "ul",
    ]

    /// Markup removed: tags, comments, and the contents of `script` and
    /// `style`. A "<" not followed by a letter, "/", "!" or "?" is text.
    /// Stops after `limit` scalars of text.
    static func stripTags(_ html: String, limit: Int = .max) -> String {
        let scalars = Array(html.unicodeScalars)
        var out: [Unicode.Scalar] = []
        var i = 0
        let n = scalars.count

        func startsWith(_ s: String, at index: Int) -> Bool {
            var j = index
            for c in s.unicodeScalars {
                guard j < n, Self.lower(scalars[j]) == c else { return false }
                j += 1
            }
            return true
        }
        func find(_ s: String, from index: Int) -> Int? {
            var j = index
            while j < n {
                if startsWith(s, at: j) { return j }
                j += 1
            }
            return nil
        }

        while i < n, out.count < limit {
            let c = scalars[i]
            guard c == "<", i + 1 < n else { out.append(c); i += 1; continue }
            let next = scalars[i + 1]
            let isTag = next == "/" || next == "!" || next == "?"
                || (next.isASCII && CharacterSet.letters.contains(next))
            guard isTag else { out.append(c); i += 1; continue }

            if startsWith("<!--", at: i) {
                i = find("-->", from: i + 4).map { $0 + 3 } ?? n
                continue
            }

            // Tag name, for block elements and script/style.
            var j = i + 1
            let closing = scalars[j] == "/"
            if closing { j += 1 }
            var name = ""
            while j < n, scalars[j].isASCII, CharacterSet.alphanumerics.contains(scalars[j]) {
                name.unicodeScalars.append(Self.lower(scalars[j]))
                j += 1
            }
            // End of the tag, skipping ">" inside quoted attribute values.
            var quote: Unicode.Scalar?
            while j < n {
                let s = scalars[j]
                if let q = quote {
                    if s == q { quote = nil }
                } else if s == "\"" || s == "'" {
                    quote = s
                } else if s == ">" {
                    break
                }
                j += 1
            }
            i = j + 1

            if !closing, name == "script" || name == "style" {
                i = find("</\(name)", from: i).flatMap { end in find(">", from: end) }.map { $0 + 1 } ?? n
                continue
            }
            if blockElements.contains(name) { out.append(" ") }
        }
        return String(String.UnicodeScalarView(out))
    }

    static func lower(_ s: Unicode.Scalar) -> Unicode.Scalar {
        (s.value >= 0x41 && s.value <= 0x5A) ? Unicode.Scalar(s.value + 0x20)! : s
    }

    static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“",
        "rdquo": "”", "laquo": "«", "raquo": "»", "middot": "·", "bull": "•", "copy": "©",
        "reg": "®", "trade": "™", "euro": "€", "deg": "°", "times": "×",
    ]

    /// Named (a common set) and numeric character references decoded; an
    /// unknown or malformed one is left as it is. `&nbsp;` becomes a space.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            let after = rest[rest.index(after: amp)...]
            if let semicolon = after.prefix(32).firstIndex(of: ";"),
               let decoded = decodeEntity(after[..<semicolon]) {
                out += decoded
                rest = after[after.index(after: semicolon)...]
            } else {
                out += "&"
                rest = after
            }
        }
        out += rest
        return out
    }

    static func decodeEntity(_ name: Substring) -> String? {
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value: UInt32?
            if digits.first == "x" || digits.first == "X" {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits, radix: 10)
            }
            guard let value, value != 0, let scalar = Unicode.Scalar(value) else { return nil }
            return scalar == "\u{A0}" ? " " : String(Character(scalar))
        }
        return namedEntities[String(name)]
    }
}

// MARK: - Dates

extension FeedParser {
    /// Feed timestamps to epoch seconds, read leniently: the fraction is dropped
    /// and an unknown zone name counts as UTC (RFC 2822 4.3).
    enum FeedDate {
        /// RSS `pubDate`. Some feeds write RFC 3339 there.
        static func rfc822(_ text: String) -> Int? {
            CivilDate.rfc822(text, unknownZone: 0) ?? rfc3339(text)
        }

        /// Atom and JSON Feed.
        static func rfc3339(_ text: String) -> Int? {
            CivilDate.iso8601(text, unknownZone: 0)?.seconds
        }
    }
}

// MARK: - Whitespace

extension FeedParser {
    /// Runs of whitespace (newlines and no-break spaces included) as one
    /// space, trimmed.
    static func collapse(_ text: String) -> String {
        var out = ""
        var pendingSpace = false
        for c in text {
            if c.isWhitespace {
                pendingSpace = !out.isEmpty
            } else {
                if pendingSpace { out.append(" ") }
                pendingSpace = false
                out.append(c)
            }
        }
        return out
    }
}
