import Foundation

// MARK: - Source definitions
//
// Where the runtime's sources come from besides `sources` in the config:
//
//   - inline sources: a widget's `source` given as an object instead of a
//     name. Each becomes a source named `inline:<sha8>` after its canonical
//     JSON (SourceConfig.inlineName), so identical definitions share one
//     fetch.
//   - the original widgets' own data, now served by the `media` and `claude`
//     source types: a media widget's player and a claudeUsage widget's
//     options become inline sources too. This is the part of the legacy
//     adapter the data layer needs.
//
// Inline sources are added to `Config.sources` when the config is decoded
// (ConfigLoader.decode); `Config.runtimeSources` adds the adapter-made ones.
// TreeReaders says which widgets read which source.

public enum InlineSources {
    /// `merged` with every inline source object under `widgets` and `views`
    /// replaced by its generated name, and the definitions added to
    /// `sources`. An object that doesn't decode as a source (no `type`) is
    /// left alone; check-config reports it. Template bodies are not
    /// searched: their inline sources exist once the templates are expanded.
    public static func extract(_ merged: AnyJSON) -> AnyJSON {
        guard case .object(var top) = merged else { return merged }
        var found: [String: AnyJSON] = [:]
        for key in ["widgets", "views"] {
            if let value = top[key] { top[key] = replace(value, found: &found) }
        }
        guard !found.isEmpty else { return merged }
        var sources = top["sources"]?.objectValue ?? [:]
        for (name, definition) in found where sources[name] == nil { sources[name] = definition }
        top["sources"] = .object(sources)
        return .object(top)
    }

    /// The name an inline definition gets; nil if it isn't one.
    public static func name(of definition: AnyJSON) -> String? {
        guard case .object(let members) = definition, members["type"]?.stringValue != nil,
              let data = try? JSONEncoder().encode(definition),
              let source = try? JSONDecoder().decode(SourceConfig.self, from: data)
        else { return nil }
        return source.inlineName
    }

    private static func replace(_ value: AnyJSON, found: inout [String: AnyJSON]) -> AnyJSON {
        switch value {
        case .object(var members):
            for (key, member) in members {
                if key == "source", let name = name(of: member) {
                    found[name] = member
                    members[key] = .string(name)
                } else {
                    members[key] = replace(member, found: &found)
                }
            }
            return .object(members)
        case .array(let items):
            return .array(items.map { replace($0, found: &found) })
        default:
            return value
        }
    }
}

// MARK: - The original widgets' sources

public enum LegacySources {
    /// The defaults layer's own sources.
    static let builtin = DefaultConfig.config.sources

    /// What an original media widget with `player` reads.
    public static func media(player: String) -> SourceConfig {
        SourceConfig(type: "media", player: [player])
    }

    /// The sources the main view's original widgets read (media players), by
    /// their inline names.
    public static func sources(of config: Config) -> [String: SourceConfig] {
        var all: [String: SourceConfig] = [:]
        for entry in DashboardLayout(config: config).entries {
            guard entry.kind == .media else { continue }
            let source = media(player: entry.widget.mediaPlayer)
            all[source.inlineName] = source
        }
        return all
    }
}

extension Config {
    /// Every source the runtime runs: `sources` (inline ones included, see
    /// ConfigLoader.decode) and the adapter-made ones of the original widgets.
    public var runtimeSources: [String: SourceConfig] {
        sources.merging(LegacySources.sources(of: self)) { named, _ in named }
    }

    /// Where a source comes from, for `vestal sources`: "config" (the user's
    /// `sources`), "builtin" (the defaults' own, unchanged), "inline" or
    /// "adapter" (an original widget's).
    public func origin(ofSource name: String) -> String {
        if let source = sources[name] {
            if name.hasPrefix("inline:") {
                return LegacySources.sources(of: self)[name] != nil ? "adapter" : "inline"
            }
            return LegacySources.builtin[name] == source ? "builtin" : "config"
        }
        return name.hasPrefix("inline:") ? "adapter" : "config"
    }
}
