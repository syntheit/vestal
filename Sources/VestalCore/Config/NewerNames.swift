/// The built-in names that came after 0.5.0. A config may have called a
/// template, function or palette of its own so before vestal did: its own wins,
/// with an info note. Every other built-in name stays an error there.
///
/// Such a built-in one also has a name that stays vestal's: `_NAME` for a
/// function, which no config can define and the presets call, and `_name` for
/// a template, which the default widgets use when the config has its own
/// (`ConfigLoader.layer`).
struct NewerNames {
    var templates: Set<String> = []
    var functions: Set<String> = []
    var palettes: Set<String> = []

    /// Tests set their own.
    static var current = NewerNames(templates: ["problems", "aiService"], functions: ["problems", "fmt_clock"],
                                    palettes: ["catppuccin", "gruvbox", "nord"])

    static func note(_ kind: String, _ name: String, path: String) -> ConfigWarning {
        ConfigWarning(kind: .invalidValue, path: path, message: "vestal has a \(kind) \"\(name)\" now too; yours is used",
                      code: "builtin-name", severity: .info)
    }
}
