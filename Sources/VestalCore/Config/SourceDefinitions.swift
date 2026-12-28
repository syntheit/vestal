import Foundation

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
