import Foundation

// MARK: - Source definitions
//
// Inline sources: a widget's `source` given as an object instead of a name.
// Each becomes a source named `inline:<sha8>` after its canonical JSON
// (SourceConfig.inlineName), so identical definitions share one fetch.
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

extension Config {
    private static let builtinSources = DefaultConfig.config.sources

    /// Where a source comes from, for `vestal sources`: "config" (the user's
    /// `sources`), "builtin" (the defaults' own, unchanged), "inline" or
    /// "health" (a systemHealth widget's host).
    public func origin(ofSource name: String) -> String {
        if name.hasPrefix("inline:") { return "inline" }
        if name.hasPrefix("host:") { return "health" }
        return Self.builtinSources[name] == sources[name] ? "builtin" : "config"
    }
}
