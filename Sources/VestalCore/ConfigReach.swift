import Foundation

// MARK: - What a config can run, read and contact
//
// For `vestal check-config --commands` and `vestal capabilities`: the
// programs a config can start, the files it reads, and the addresses it asks
// or links to, each with its place in the config and what triggers it. Static,
// from the expanded config, so it lists too much rather than too little:
// text is given as written, its holes never evaluated, and a secret only by
// its name. A user's templates are read as written too, used or not.

public struct ConfigReach {
    public struct Entry: Equatable, Sendable {
        public enum Subject: Equatable, Sendable {
            /// An argv, the environment keys it gets, and where its program is
            /// on this machine (nil: not found).
            case program([String], environment: [String], resolved: String?)
            case file(String)
            case address(Address)

            var withoutData: Subject {
                guard case .address(var address) = self else { return self }
                address.dataFrom = []
                return .address(address)
            }
        }

        public var pointer: String
        public var layer: ConfigLayer
        /// The source, secret, action, picture or link it belongs to.
        public var owner: String
        /// What makes it happen: the owner, and when.
        public var trigger: String
        public var subject: Subject
        /// Set when only the other platform's block defines it.
        public var platform: ConfigPlatform?

        var isProgram: Bool { if case .program = subject { return true } else { return false } }
        var isFile: Bool { if case .file = subject { return true } else { return false } }
        var isAddress: Bool { if case .address = subject { return true } else { return false } }

        /// A program's; empty for the others.
        public var argv: [String] {
            if case .program(let argv, _, _) = subject { return argv }
            return []
        }

        public var json: AnyJSON {
            var object: [String: AnyJSON] = [
                "pointer": .string(pointer), "layer": .string(layer.rawValue), "trigger": .string(trigger),
            ]
            func strings(_ list: [String]) -> AnyJSON { .array(list.map(AnyJSON.string)) }
            switch subject {
            case .program(let argv, let environment, let resolved):
                object["env"] = strings(environment)
                object["argv"] = strings(argv)
                object["program"] = .string(argv.first ?? "")
                object["found"] = .bool(resolved != nil)
                if let resolved { object["path"] = .string(resolved) }
            case .file(let path):
                object["path"] = .string(path)
            case .address(let address):
                object["address"] = .string(address.text)
                object["host"] = address.host.map(AnyJSON.string) ?? .null
                object["secrets"] = strings(address.secrets)
                object["env"] = strings(address.environment)
                object["dataFrom"] = strings(address.dataFrom)
            }
            if let platform { object["platform"] = .string(platform.rawValue) }
            return .object(object)
        }

        /// The entry for people: its place, and a line for each thing to know.
        var text: String {
            var place = pointer
            if layer == .defaults { place += " (built-in defaults)" }
            if let platform { place = "[\(platform.rawValue)] " + place }
            var lines = [place, "  trigger: \(trigger)"]
            switch subject {
            case .program(let argv, let environment, let resolved):
                if !environment.isEmpty { lines.append("  env: \(environment.joined(separator: ", "))") }
                lines.append("  program: \(argv.first ?? "") (" + (resolved.map { "found: \($0)" } ?? "not found on PATH") + ")")
                lines.append("  argv: \(AnyJSON.array(argv.map(AnyJSON.string)).canonicalText())")
            case .file(let path):
                lines.append("  file: \(path)")
            case .address(let address):
                lines.append("  host: \(address.host ?? "not known from the config's text")")
                lines.append("  address: \(address.text)")
                let sent = address.secrets.map { "secret \"\($0)\"" } + address.environment.map { "$" + $0 }
                if !sent.isEmpty { lines.append("  sends: \(sent.joined(separator: ", "))") }
                for source in address.dataFrom { lines.append("  can send data from source \(source)") }
            }
            return lines.map(ConfigReach.printable).joined(separator: "\n") + "\n"
        }
    }

    /// `text` on one line, with its control, direction and invisible
    /// characters as JSON escapes: the config must not rewrite the report on it.
    static func printable(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                return String(scalar).utf16.map { unit in
                    let hex = String(unit, radix: 16)
                    return "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                }.joined()
            default: return String(scalar)
            }
        }.joined()
    }

    /// An address as the config writes it, and what a request to it can carry.
    public struct Address: Equatable, Sendable {
        public var text: String
        /// The host and port, when the config's own text settles them.
        public var host: String?
        /// Names, never values.
        public var secrets: [String] = []
        /// Environment variables: `$env` ones, and those that hold a secret.
        public var environment: [String] = []
        /// The sources whose data the address can hold: names, or the pointer
        /// of an inline source.
        public var dataFrom: [String] = []

        init(_ text: String) {
            self.text = text
            // Anything else before the path (a hole, a backslash, a second `@`)
            // is read differently by vestal's requests and by browsers.
            let pattern = #"^https?://([a-z0-9._~%!$&'()*+,;=:-]*@)?((\[[0-9a-f:.]+\]|[a-z0-9._-]+)(:[0-9]*)?)([/?#]|$)"#
            let lower = text.trimmingCharacters(in: .whitespaces).lowercased(), whole = NSRange(lower.startIndex..., in: lower)
            host = (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: lower, range: whole)
                .flatMap { Range($0.range(at: 2), in: lower) }.map { String(lower[$0]) }
        }
    }

    /// In the order of their pointers.
    public private(set) var entries: [Entry] = []
    public var programs: [Entry] { entries.filter(\.isProgram) }
    /// The places whose popups open too many others to follow them all: what
    /// those do is not in `entries`.
    public private(set) var incomplete: [String] = []

    private let user: [String: AnyJSON]
    private let platform: ConfigPlatform
    private let environment: [String: String]
    /// The config as written, defaults included.
    private let merged: AnyJSON
    private let config: Config
    private let model: RenderConfigModel
    private let readers: TreeReaders
    /// The fields of a widget or action that give what is below it data.
    private typealias Scope = [String: AnyJSON]
    private var popups: [(widget: AnyJSON, place: [String], scopes: [Scope])] = []
    /// The sources that actions fetch, by name; `*` is all of them.
    private var refreshed: Set<String> = []

    /// `user` is the top level of the user's file.
    public init(user: [String: AnyJSON], platform: ConfigPlatform, environment: [String: String]) {
        let merged = ConfigLoader.layer(defaults: DefaultConfig.tree, user: user, platform: platform)
        var expanded = ConfigExpansion.expand(merged)
        expanded.userViews = ConfigLoader.userViews(of: user, platform: platform)
        self.init(merged, expanded, user: user, platform: platform, environment: environment)
    }

    /// Without the user's own layer, so that every pointer counts as one into it.
    init(_ loaded: LoadedConfig, platform: ConfigPlatform, environment: [String: String]) {
        self.init(loaded.merged, loaded.expanded, user: [:], platform: platform, environment: environment)
    }

    private init(_ merged: AnyJSON, _ expanded: ExpandedConfig, user: [String: AnyJSON], platform: ConfigPlatform,
                 environment: [String: String]) {
        self.user = user
        self.platform = platform
        self.environment = environment
        self.merged = merged
        config = ConfigLoader.decode(expanded)
        model = RenderConfigModel(expanded: expanded)
        readers = TreeReaders(model: model)
        addWidgets()
        addSources()
        addSecrets()
        addBackground()
        entries = entries.enumerated().sorted {
            ($0.element.pointer, $0.offset) < ($1.element.pointer, $1.offset)
        }.map(\.element)
    }

    private mutating func add(_ subject: Entry.Subject, at segments: [String], _ owner: String, _ when: String) {
        let origin = ConfigDiagnostics.origin(of: segments, user: user, platform: platform)
        let trigger = owner + when
        let entry = Entry(pointer: origin.pointer, layer: origin.layer, owner: owner, trigger: trigger, subject: subject)
        let same = entries.firstIndex {
            $0.pointer == entry.pointer && $0.trigger == trigger && $0.subject.withoutData == entry.subject.withoutData
        }
        guard let same else { return entries.append(entry) }
        // One link, seen among the data of each case of a switch.
        if case .address(var address) = entry.subject, case .address(let seen) = entries[same].subject {
            address.dataFrom = Set(address.dataFrom + seen.dataFrom).sorted()
            entries[same].subject = .address(address)
        }
    }

    private func program(_ argv: [String], environment keys: [String] = []) -> Entry.Subject {
        .program(argv, environment: keys.sorted(),
                 resolved: argv.first.flatMap { CommandRunner.resolveExecutable($0, environment: environment) })
    }

    // MARK: Sources

    private mutating func addSources() {
        // The default view counts only where it can come on screen.
        let read = (model.expanded.userViews ?? []).reduce(readers.reachable) { $0.union(readers.sources(in: $1)) }
        for (name, source) in config.sources.sorted(by: { $0.key < $1.key }) {
            let isRead = read.contains(name)
            let isRefreshed = refreshed.contains(name) || refreshed.contains("*")
            // One of a built-in type, or that the defaults define, is only
            // fetched when something reads or refreshes it.
            let isDefined = config.origin(ofSource: name) != "builtin"
                && (!source.isVisibleOnly || source.argv != nil || !["system", "media", "claude", "codex"].contains(source.type))
            guard isRead || isRefreshed || isDefined else { continue }
            let (place, owner) = self.place(ofSource: name)
            add(source, at: place, owner, isRead ? ", while the dashboard is shown"
                : isRefreshed ? ", when an action refreshes it" : ", when something reads it")
        }
    }

    private mutating func add(_ source: SourceConfig, at place: [String], _ owner: String, _ demand: String) {
        let when = ", every \(source.refresh)" + (source.isWatched ? " and when it changes" : "") + (source.isVisibleOnly ? demand : ", shown or hidden")
        func at(_ field: String) -> [String] { pointer(place, field) }
        if let argv = source.program, !argv.isEmpty {
            let isFallback = source.type == "claude" && source.backend != "cli"
            add(program(argv, environment: source.type == "command" ? Array((source.env ?? [:]).keys) : []),
                at: at(source.type == "flake" ? "path" : "argv"), owner,
                when + (isFallback ? ", when the usage API gives no answer" : ""))
        }
        if let argv = source.helper(on: platform), !entries.contains(where: { $0.argv == argv }) {
            let notifies = ["timer": ", when a phase of the timer ends", "calendar": ", before each event"]
            add(program(argv), at: at(source.type == "calendar" ? "remind" : "type"), owner, notifies[source.type] ?? when)
        }
        /// `text` and the rest of a request to it.
        func request(_ text: String, _ field: String) {
            let sent = SourceConfig(type: "http", url: text, method: source.method, headers: source.headers,
                                    body: source.method == "GET" ? nil : source.body)
            add(.address(address(sent)), at: at(field), owner, when)
        }
        switch source.type {
        case "http":
            if let url = source.url { request(url, "url") }
            for url in source.also ?? [] { request(url, "also") }
        case "file":
            if let path = source.path { add(.file(path), at: at("path"), owner, when) }
        case "calendar":
            for text in source.caldav ?? [] { request(text, "caldav") }
            for text in source.ics ?? [] {
                if Self.isLocal(text) { add(.file(text), at: at("ics"), owner, when) } else { request(text, "ics") }
            }
            if let profile = source.thunderbird {
                add(.file(profile.isEmpty ? "the default Thunderbird profile" : profile), at: at("thunderbird"), owner, when)
            }
        case "claude" where source.backend != "cli":
            let login = " (with Claude Code's login)" + when
            add(.file("~/.claude/.credentials.json"), at: at("type"), owner, login)
            add(.address(Address(ClaudeOAuthUsage.url.absoluteString)), at: at("type"), owner, login)
        case "flake" where source.behind == true:
            request(FlakeInputs.graphQLURL, "behind")
        default:
            break
        }
    }

    /// The address of `sent`, and the secrets that go there.
    private func address(_ sent: SourceConfig) -> Address {
        var address = Address(sent.url ?? "")
        address.secrets = LoadTimeText.names(of: "secrets", in: sent).sorted()
        address.environment = LoadTimeText.names(of: "env", in: sent)
            .union(address.secrets.compactMap { config.secrets[$0]?.env }).sorted()
        return address
    }

    /// Whether an `ics` entry, a picture or a link names a file. A hole may
    /// hold a scheme, or a part of one, unless a `/`, `~` or `.` comes first.
    static func isLocal(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("file:") { return true }
        guard text.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil else { return false }
        return text.range(of: "{{").map { hole in "/~.".contains { text[..<hole.lowerBound].hasPrefix(String($0)) } } ?? true
    }

    /// Where `name` is written, and what to call it.
    func place(ofSource name: String) -> (segments: [String], owner: String) {
        if let written = value(["sources", name])?.objectValue {
            let type = written["type"]?.stringValue ?? ""
            let isTemplate = SourceConfig.keysByType[SourceConfig.canonicalType(type)] == nil
            return (["sources", name], "source \"\(name)\"" + (isTemplate ? " (template \"\(type)\")" : ""))
        }
        let path = model.expanded.inlineSourcePaths[name] ?? ""
        let written = ConfigDiagnostics.segments(of: path, in: merged)
        let place = owner(of: written)
        if name.hasPrefix("host:") {
            // The first systemHealth with a host of this name made its source.
            let hostName = String(name.dropFirst("host:".count)), host = Array(written.dropLast())
            return (value(host + ["name"]) == .string(hostName) ? host : place.segments, "\(place.name), host \"\(hostName)\"")
        }
        // What is below may be a template's.
        if value(written)?.objectValue?["type"] != nil { return (written, "an inline source of \(place.name)") }
        let type = value(place.segments)?.objectValue?["type"]?.stringValue
        return (place.segments, "an inline source of \(place.name)" + (type.map { !WidgetTypes.all.contains($0) ? " (\($0))" : "" } ?? ""))
    }

    // MARK: Secrets

    private mutating func addSecrets() {
        for (name, secret) in config.secrets.sorted(by: { $0.key < $1.key }) {
            let isDefault = value(["secrets", name]) == nil
            if let file = secret.file { add(.file(file), at: ["secrets", name, "file"], "secret \"\(name)\"", ", when the config loads") }
            if let argv = secret.command, !argv.isEmpty {
                add(program(argv), at: ["secrets", name, "command"], "secret \"\(name)\"" + (isDefault ? " (built-in default)" : ""),
                    ", when a source or an action first needs it after a load, and after an HTTP 401 or 403")
            }
        }
    }

    // MARK: Widgets, actions and the background

    private mutating func addBackground() {
        guard let background = model.backgroundSpec, background.type == "artmesh", let artwork = background.artwork else { return }
        // Its text is an expression.
        add(link: artwork.stringValue.map { .object(["expr": .string($0)]) } ?? artwork,
            at: [pointer(["theme", "background"], "artwork")], "the background", "",
            scopes: [["source": background.source.map(AnyJSON.string) ?? .null]])
    }

    private mutating func addWidgets() {
        let top = model.expanded.top
        for root in ["widgets", "keys"] {
            for (key, value) in (top[root]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) { walk(value, at: [root, key], []) }
        }
        for (name, view) in (top["views"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            for (i, child) in (view.objectValue?["children"]?.arrayValue ?? []).enumerated() {
                walk(child, at: ["views", name, "children", String(i)], [])
            }
            for (key, action) in (view.objectValue?["keys"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                walk(action, at: ["views", name, "keys", key], [])
            }
        }
        for (name, template) in (top["templates"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            walk(template, at: ["templates", name], [])
        }
        // Popups are expanded as they open, each once. A template can make new
        // ones without end, so only so many values are looked at.
        var opened: Set<Popup> = []
        var left = Self.maxPopupValues
        while !popups.isEmpty {
            let next = popups
            popups = []
            for (written, place, scopes) in next {
                var computed: [AnyJSON] = []
                let popup = Popup(widget: expand(popup: written, &computed), place: place,
                                  reads: computed.isEmpty ? [] : reads(computed.flatMap(Self.expressions), scopes))
                guard opened.insert(popup).inserted else { continue }
                left -= Self.size(popup.widget)
                guard left > 0 else {
                    let pointer = ConfigDiagnostics.origin(of: place, user: user, platform: platform).pointer
                    if !incomplete.contains(pointer) { incomplete.append(pointer) }
                    continue
                }
                walk(popup.widget, at: place, popup.reads.map { ["source": .string($0)] })
            }
        }
        incomplete.sort()
    }

    private static let maxPopupValues = 200_000

    private static func size(_ value: AnyJSON) -> Int {
        switch value {
        case .object(let members): return members.values.reduce(1) { $0 + size($1) }
        case .array(let items): return items.reduce(1) { $0 + size($1) }
        default: return 1
        }
    }

    /// A popup, expanded: it sees nothing of the widget that opens it but the
    /// values worked out at the click, which read the sources `reads`.
    private struct Popup: Hashable {
        var widget: AnyJSON
        var place: [String]
        var reads: [String]
    }

    private func expand(popup: AnyJSON, _ computed: inout [AnyJSON]) -> AnyJSON {
        let params = popup.objectValue?["type"]?.stringValue.flatMap(model.expanded.registry.lookup)?.params
        return ConfigExpansion.popup(popup, registry: model.expanded.registry, widgets: model.widgets) { field, written in
            computed.append(written)
            // What is worked out as the popup opens stays as written
            // where the template allows.
            guard let params else { return ComputedValue.mark(written) }
            guard written.stringValue != nil, let param = params[field], param.enumValues == nil, param.accepts(written) else {
                return ComputedValue.unknown
            }
            return ComputedValue.mark(written)
        }.widget
    }

    private static func scope(_ members: [String: AnyJSON]) -> Scope {
        members.filter { ["source", "input", "vars", "items", "$params"].contains($0.key) }
    }

    /// The scopes of the cases in which a switch's own action is used: each
    /// takes it over, data and all.
    private static func cases(of members: [String: AnyJSON], _ scopes: [Scope]) -> [[Scope]] {
        guard members["type"]?.stringValue == "switch" else { return [] }
        let cases = (members["cases"]?.objectValue ?? [:]).sorted { $0.key < $1.key }.map(\.value) + [members["default"]].compactMap { $0 }
        return cases.compactMap(\.objectValue).filter { $0["action"] == nil }.flatMap { chosen -> [[Scope]] in
            let inner = scopes + [scope(chosen)]
            return [inner] + Self.cases(of: chosen, inner)
        }
    }

    /// `scopes`: those of what is around `value`, outermost first.
    private mutating func walk(_ value: AnyJSON, at place: [String], _ scopes: [Scope]) {
        switch value {
        case .object(let members):
            var place = place
            if let widget = members["$widget"]?.stringValue { place = ["widgets", widget] }
            let scopes = scopes + [Self.scope(members)]
            let name = owner(of: place).name
            let click = " (a click or its key)"
            func places(_ value: AnyJSON, _ field: String) -> [[String]] { locate(ComputedValue.raw(value), field: field, in: place) }
            if let run = members["run"], case .array(let items) = run {
                let argv = items.compactMap(Self.text)
                if !argv.isEmpty {
                    let subject = program(argv, environment: Array((members["env"]?.objectValue ?? [:]).keys))
                    for found in places(run, "run") { add(subject, at: found, "an action of \(name)", click) }
                }
            }
            if let target = members["open"] {
                add(link: target, at: places(target, "open"), "a link of \(name)", click, scopes: scopes)
            }
            if let target = members["request"], let text = Self.text(target) {
                var sent = RequestAction.written(members)
                sent.url = text
                var address = address(sent), expressions: [String] = []
                _ = sent.mapLoadTimeText { expressions += Self.expressions(.string($0)); return $0 }
                address.dataFrom = sourceNames(expressions, scopes)
                for found in places(target, "request") { add(.address(address), at: found, "an action of \(name)", click) }
            }
            if let file = members["toggleTodo"], let path = Self.text(file) {
                for found in places(file, "toggleTodo") {
                    add(.file(path), at: found, "an action of \(name)", click + ", which ticks a task off in it")
                }
            }
            if let habit = members["toggleHabit"] {
                for source in members["source"]?.stringValue.map({ [$0] }) ?? reads(["."], scopes) {
                    guard let path = model.sources[source]?.path else { continue }
                    for found in places(habit, "toggleHabit") {
                        add(.file(path), at: found, "an action of \(name)", click + ", which marks a habit in it")
                    }
                }
            }
            if members["type"]?.stringValue == "image", let picture = members["src"] {
                add(link: picture, at: places(picture, "src"), "a picture of \(name)", "", scopes: scopes)
            }
            for names in [members["refresh"], members["refreshAfter"]].compactMap({ $0 }) {
                for name in names.arrayValue ?? [names] {
                    if let name = name.stringValue {
                        refreshed.insert(name)
                    } else if ComputedValue.value(of: name) != nil {
                        refreshed.insert("*")  // a popup's parameter
                    }
                }
            }
            if place[0] == "templates", let json = members["source"], let source = ConfigExpansion.decodeSource(json),
               ConfigExpansion.isUsable(source) {
                for found in places(json, "source") {
                    add(source, at: found, "an inline source of \(name)", ", when something reads it")
                }
            }
            for (key, child) in members.sorted(by: { $0.key < $1.key }) where !Self.dataKeys.contains(key) {
                if key == "popup", place[0] != "templates", child.objectValue != nil {
                    popups.append((child, place, scopes))
                } else if key == "cases", case .object(let cases) = child {
                    // Their names are the user's, whatever they look like.
                    for (_, widget) in cases.sorted(by: { $0.key < $1.key }) { walk(widget, at: place, scopes) }
                } else {
                    walk(child, at: place, scopes)
                    if key == "action" {
                        for scopes in Self.cases(of: members, scopes) { walk(child, at: place, scopes) }
                    }
                }
            }
        case .array(let items):
            for item in items { walk(item, at: place, scopes) }
        default:
            break
        }
    }

    /// What holds no widget or action.
    private static let dataKeys = WidgetTypes.internalKeys.union(["$computed", "source", "vars", "env"])

    /// A link or the address of a picture.
    private mutating func add(link value: AnyJSON, at places: [[String]], _ owner: String, _ when: String, scopes: [Scope]) {
        guard let written = Self.text(value) else { return }
        // A popup's value is worked out before its templates see it.
        let text = value.stringValue == nil ? written : Self.bindParameters(written, scopes)
        let subject: Entry.Subject
        if Self.isLocal(text) {
            subject = .file(text)
        } else {
            var address = Address(text)
            let expressions = Self.expressions(value)
            if !expressions.isEmpty {
                address.dataFrom = sourceNames(expressions, scopes)
            }
            subject = .address(address)
        }
        for place in places { add(subject, at: place, owner, when) }
    }

    private func reads(_ expressions: [String], _ scopes: [Scope]) -> [String] {
        TreeReaders.reads(expressions, in: scopes, model: model).sorted()
    }

    /// Those by name; an inline source by its pointer.
    private func sourceNames(_ expressions: [String], _ scopes: [Scope]) -> [String] {
        reads(expressions, scopes).map { name in
            name.hasPrefix("inline:") ? JSONPositions.pointer(place(ofSource: name).segments) : name
        }.sorted()
    }

    /// `text` with the holes that only name a template parameter filled in,
    /// where `scopes` settle it. Any other hole may depend on data or the time.
    private static func bindParameters(_ text: String, _ scopes: [Scope]) -> String {
        let params = scopes.reduce([:]) { ConfigExpansion.parameters(below: $1, in: $0) }
        guard params["params"] != nil, case .success(let template) = TextTemplate.parse(text) else { return text }
        return template.parts.map { part in
            switch part {
            case .literal(let literal): return literal
            case .hole(let expression, _):
                return ConfigExpansion.parameter(expression, in: params).map { TextTemplate.stringify(JQValue($0)) } ?? "{{ \(expression) }}"
            }
        }.joined()
    }

    /// A text field as written, an `{"expr"}` as a hole.
    private static func text(_ value: AnyJSON) -> String? {
        guard value != ComputedValue.unknown else { return "{{ … }}" }
        let raw = ComputedValue.raw(value)
        return raw.stringValue ?? raw.objectValue?["expr"]?.stringValue.map { "{{ \($0) }}" }
    }

    /// The expressions of a text field. Text that can't be read as a template
    /// is given whole.
    private static func expressions(_ value: AnyJSON) -> [String] {
        let raw = ComputedValue.raw(value)
        if let expression = raw.objectValue?["expr"]?.stringValue { return [expression] }
        guard let text = raw.stringValue, TextTemplate.hasHoles(text) else { return [] }
        guard case .success(let template) = TextTemplate.parse(text) else { return [text] }
        return template.holes.map(\.expression)
    }

    // MARK: Places

    private func value(_ segments: [String]) -> AnyJSON? { ConfigDiagnostics.value(at: segments, in: merged) }

    /// The widget, view, key or template that `segments` leads into: its
    /// place, and what to call it.
    private func owner(of segments: [String]) -> (segments: [String], name: String) {
        guard segments.count >= 2 else { return (segments, "the config") }
        let kind = ["widgets": "widget", "views": "view", "keys": "key", "templates": "template"][segments[0]] ?? segments[0]
        return (Array(segments.prefix(kind == "view" ? 4 : 2)), "\(kind) \"\(segments[1])\"")
    }

    /// `place`'s `field`, or where a template or the type's default gives it.
    private func pointer(_ place: [String], _ field: String) -> [String] {
        let written = value(place)?.objectValue ?? [:]
        if written[field] != nil { return place + [field] }
        if place.dropLast().last == "hosts", written["url"] != nil { return place + ["url"] }
        guard let type = written["type"]?.stringValue, !WidgetTypes.all.contains(type) else { return place }
        // The default type of a widget or source that the user has changed is not to blame.
        func layer(_ segments: [String]) -> ConfigLayer { ConfigDiagnostics.origin(of: segments, user: user, platform: platform).layer }
        return layer(place + ["type"]) == layer(place) ? place + ["type"] : place
    }

    /// Where the config writes `wanted` in `place`: every such `field`, else
    /// the first place that has it, else `place`, when a template puts it together.
    private func locate(_ wanted: AnyJSON, field: String, in place: [String]) -> [[String]] {
        var found: [[String]] = []
        func search(_ node: AnyJSON, _ path: [String]) {
            if node == wanted { found.append(path) }
            switch node {
            case .object(let members): for (key, child) in members.sorted(by: { $0.key < $1.key }) { search(child, path + [key]) }
            case .array(let items): for (i, child) in items.enumerated() { search(child, path + [String(i)]) }
            default: break
            }
        }
        if let node = value(place) { search(node, place) }
        let fields = found.filter { $0.last == field }
        return !fields.isEmpty ? fields : [found.first ?? pointer(place, field)]
    }
}
