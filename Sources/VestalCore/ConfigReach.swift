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
                lines.append("  argv: \(AnyJSON.array(argv.map(AnyJSON.string)).compactPrinted())")
            case .file(let path):
                lines.append("  file: \(path)")
            case .address(let address):
                lines.append("  host: \(address.host ?? "not known until the address is worked out")")
                lines.append("  address: \(address.text)")
                let sent = address.secrets.map { "secret \"\($0)\"" } + address.environment.map { "$" + $0 }
                if !sent.isEmpty { lines.append("  sends: \(sent.joined(separator: ", "))") }
                for source in address.dataFrom { lines.append("  can send data from source \(source)") }
            }
            return lines.joined(separator: "\n") + "\n"
        }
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
            let lower = text.lowercased()
            guard let scheme = ["https://", "http://"].first(where: lower.hasPrefix) else { return }
            // Browsers take a backslash for a slash.
            let authority = lower.dropFirst(scheme.count).prefix { !"/?#\\".contains($0) }
            guard !authority.isEmpty, !authority.contains("{{") else { return }
            host = authority.split(separator: "@").last.map(String.init)
        }
    }

    /// In the order of their pointers.
    public private(set) var entries: [Entry] = []
    public var programs: [Entry] { entries.filter(\.isProgram) }

    private let user: [String: AnyJSON]
    private let platform: ConfigPlatform
    private let environment: [String: String]
    /// The config as written, defaults included.
    private let merged: AnyJSON
    private let config: Config
    private let model: RenderConfigModel
    private let readers: TreeReaders
    private var popups: [(widget: AnyJSON, place: [String], scopes: [[String: AnyJSON]])] = []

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
        addSources()
        addSecrets()
        addBackground()
        addWidgets()
        entries = entries.enumerated().sorted {
            ($0.element.pointer, $0.offset) < ($1.element.pointer, $1.offset)
        }.map(\.element)
    }

    private mutating func add(_ subject: Entry.Subject, at segments: [String], _ owner: String, _ when: String) {
        let origin = ConfigDiagnostics.origin(of: segments, user: user, platform: platform)
        let entry = Entry(pointer: origin.pointer, layer: origin.layer, owner: owner, trigger: owner + when, subject: subject)
        if !entries.contains(entry) { entries.append(entry) }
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
            // One of a built-in type, or that the defaults define, is only
            // fetched when something reads it.
            let isDefined = config.origin(ofSource: name) != "builtin"
                && (!source.isVisibleOnly || !["system", "media", "claude", "codex"].contains(source.type))
            guard isRead || isDefined else { continue }
            let (place, owner) = self.place(ofSource: name)
            add(source, at: place, owner, isRead: isRead)
        }
    }

    private mutating func add(_ source: SourceConfig, at place: [String], _ owner: String, isRead: Bool) {
        let when = ", every \(source.refresh)"
            + (!source.isVisibleOnly ? ", shown or hidden" : isRead ? ", while the dashboard is shown" : "")
        func at(_ field: String) -> [String] { pointer(place, field) }
        if let argv = source.program, !argv.isEmpty {
            let isFallback = source.type == "claude" && source.backend != "cli"
            add(program(argv, environment: source.type == "command" ? Array((source.env ?? [:]).keys) : []),
                at: at(source.type == "flake" ? "path" : "argv"), owner,
                when + (isFallback ? ", when the usage API gives no answer" : ""))
        }
        if let argv = source.helper(on: platform), !entries.contains(where: { $0.argv == argv }) {
            add(program(argv), at: at("type"), owner, when)
        }
        /// `text` and the rest of a request to it.
        func request(_ text: String, _ field: String) {
            var address = Address(text)
            let sent = SourceConfig(type: "http", url: text, method: source.method, headers: source.headers,
                                    body: source.method == "POST" ? source.body : nil)
            address.secrets = ((try? LoadTimeText.names(of: "secrets", in: sent)) ?? []).sorted()
            address.environment = ((try? LoadTimeText.names(of: "env", in: sent)) ?? [])
                .union(address.secrets.compactMap { config.secrets[$0]?.env }).sorted()
            add(.address(address), at: at(field), owner, when)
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

    /// Whether an `ics` entry, a picture or a link names a file; one that
    /// starts with a hole may be either.
    static func isLocal(_ text: String) -> Bool {
        if text.lowercased().hasPrefix("file:") { return true }
        return !text.hasPrefix("{{") && text.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil
    }

    /// Where `name` is written, and what to call it.
    func place(ofSource name: String) -> (segments: [String], owner: String) {
        if let written = value(["sources", name])?.objectValue {
            let type = written["type"]?.stringValue ?? ""
            let isTemplate = SourceConfig.keysByType[SourceConfig.canonicalType(type)] == nil
            return (["sources", name], "source \"\(name)\"" + (isTemplate ? " (template \"\(type)\")" : ""))
        }
        for (key, widget) in (value(["widgets"])?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            // The first widget with a host of this name made its source.
            for (i, host) in (widget.objectValue?["hosts"]?.arrayValue ?? []).enumerated() {
                guard let host = host.objectValue, let hostName = host["name"]?.stringValue, name == "host:\(hostName)",
                      host["url"] != nil, host["source"] == nil else { continue }
                return (["widgets", key, "hosts", String(i)], "widget \"\(key)\", host \"\(hostName)\"")
            }
        }
        let path = model.expanded.inlineSourcePaths[name] ?? ""
        let written = ConfigDiagnostics.segments(of: path, in: merged)
        let place = owner(of: written)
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
                    ", when a source first needs it after a load, and after an HTTP 401 or 403")
            }
        }
    }

    // MARK: Widgets, actions and the background

    private mutating func addBackground() {
        guard let background = model.backgroundSpec, background.type == "artmesh", let artwork = background.artwork else { return }
        let expression = artwork.stringValue.map { "{{ \($0) }}" } ?? Self.text(artwork)
        guard let expression else { return }
        add(link: expression, at: pointer(["theme", "background"], "artwork"), "the background", "",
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
        // Popups are expanded as they open, within the limits of the load.
        var opened = 0
        for _ in 0..<ConfigExpansion.maxClicks {
            let next = popups[opened...].prefix(ConfigExpansion.maxPopups - opened)
            opened += next.count
            for popup in next {
                let params = popup.widget.objectValue?["type"]?.stringValue.flatMap(model.expanded.registry.lookup)?.params
                var computed: [AnyJSON] = []
                let widget = ConfigExpansion.popup(popup.widget, registry: model.expanded.registry, widgets: model.widgets) { field, written in
                    computed.append(written)
                    // What is worked out as the popup opens stays as written
                    // where the template allows.
                    guard let params else { return ComputedValue.mark(written) }
                    guard written.stringValue != nil, let param = params[field], param.enumValues == nil, param.accepts(written) else {
                        return ComputedValue.unknown
                    }
                    return ComputedValue.mark(written)
                }.widget
                walk(widget, at: popup.place, popup.scopes + [["input": .array(computed)]])
            }
        }
    }

    /// The fields that give the widgets and actions below them data.
    private static let scopeFields: Set<String> = ["source", "input", "vars", "items", "$params"]

    /// `scopes`: those fields of what is around `value`, outermost first.
    private mutating func walk(_ value: AnyJSON, at place: [String], _ scopes: [[String: AnyJSON]]) {
        switch value {
        case .object(let members):
            var place = place
            if let widget = members["$widget"]?.stringValue { place = ["widgets", widget] }
            let scopes = scopes + [members.filter { Self.scopeFields.contains($0.key) }]
            let name = owner(of: place).name
            let click = " (a click or its key)"
            if case .array(let items)? = members["run"] {
                let argv = items.compactMap(Self.text)
                if !argv.isEmpty {
                    add(program(argv, environment: Array((members["env"]?.objectValue ?? [:]).keys)),
                        at: locate(.array(items), field: "run", in: place), "an action of \(name)", click)
                }
            }
            if let target = members["open"].flatMap(Self.text) {
                add(link: target, at: locate(.string(target), field: "open", in: place), "a link of \(name)", click, scopes: scopes)
            }
            if let path = members["toggleTodo"].flatMap(Self.text) {
                add(.file(path), at: locate(.string(path), field: "toggleTodo", in: place), "an action of \(name)",
                    click + ", which ticks a task off in it")
            }
            if members["type"]?.stringValue == "image", let picture = members["src"].flatMap(Self.text) {
                add(link: picture, at: locate(.string(picture), field: "src", in: place), "a picture of \(name)", "", scopes: scopes)
            }
            if place[0] == "templates", let json = members["source"], let source = ConfigExpansion.decodeSource(json),
               ConfigExpansion.isUsable(source) {
                add(source, at: locate(json, field: "source", in: place), "an inline source of \(name)", isRead: false)
            }
            for (key, child) in members.sorted(by: { $0.key < $1.key }) where !key.hasPrefix("$") && key != "source" {
                if key == "popup", place[0] != "templates", child.objectValue != nil {
                    popups.append((child, place, scopes))
                } else {
                    walk(child, at: place, scopes)
                }
            }
        case .array(let items):
            for item in items { walk(item, at: place, scopes) }
        default:
            break
        }
    }

    /// A link or the address of a picture, with the parameters of its template
    /// filled in.
    private mutating func add(link written: String, at segments: [String], _ owner: String, _ when: String, scopes: [[String: AnyJSON]]) {
        let params = scopes.reduce(into: [:]) { $0.merge($1["$params"]?.objectValue ?? [:]) { _, new in new } }
        let bound = ConfigExpansion.bindParameters(.object(["url": .string(written)]), params).objectValue?["url"]?.stringValue
        let text = (bound ?? written).replacingOccurrences(of: "{{{{", with: "{{")
        guard !Self.isLocal(text) else { return add(.file(text), at: segments, owner, when) }
        var address = Address(text)
        if TextTemplate.hasHoles(written) {
            let read = scopes.reversed().reduce(.string(written)) { inner, scope in
                AnyJSON.object(scope.merging(["children": .array([inner])]) { _, new in new })
            }
            address.dataFrom = TreeReaders.reads(read, model: model).map { name in
                name.hasPrefix("inline:") ? JSONPositions.pointer(place(ofSource: name).segments) : name
            }.sorted()
        }
        add(.address(address), at: segments, owner, when)
    }

    /// A text field as written: a value that a popup works out when it opens
    /// too, and an `{"expr"}` as a hole.
    private static func text(_ value: AnyJSON) -> String? {
        guard value != ComputedValue.unknown else { return "{{ … }}" }
        let raw = ComputedValue.raw(value)
        return raw.stringValue ?? raw.objectValue?["expr"]?.stringValue.map { "{{ \($0) }}" }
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
        if place.count == 4, place[2] == "hosts" { return place + ["url"] }
        guard let type = written["type"]?.stringValue, !WidgetTypes.all.contains(type) else { return place }
        // The default type of a widget or source that the user has changed is not to blame.
        func layer(_ segments: [String]) -> ConfigLayer { ConfigDiagnostics.origin(of: segments, user: user, platform: platform).layer }
        return layer(place + ["type"]) == layer(place) ? place + ["type"] : place
    }

    /// Where the config writes `wanted` in `place`, best as a `field`; `place`
    /// when a template puts it together.
    private func locate(_ wanted: AnyJSON, field: String, in place: [String]) -> [String] {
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
        return found.first { $0.last == field } ?? found.first ?? pointer(place, field)
    }
}
