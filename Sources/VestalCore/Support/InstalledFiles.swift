import Foundation

/// The files vestal ships beside its program: `Contents/Resources` in the app
/// bundle, `share/vestal` one or two levels above any other executable.
public enum InstalledFiles {
    private static func roots(_ executable: String) -> (bundle: String, shares: [String]) {
        let bin = URL(fileURLWithPath: executable).resolvingSymlinksInPath().deletingLastPathComponent()
        func path(_ relative: String) -> String { bin.appendingPathComponent(relative).standardized.path }
        return (path("../Resources"), [path("../share/vestal"), path("../../share/vestal")])
    }

    /// Where the typefaces (one directory per family) and the Phosphor icon
    /// fonts are: `$VESTAL_FONT_DIRS` (colon-separated, for development
    /// builds), then what is installed. The UIs load every one that exists.
    public static func fontDirectories(environment: [String: String] = ProcessInfo.processInfo.environment,
                                       executable: String = CLI.executablePath) -> [String] {
        let roots = roots(executable)
        return (environment["VESTAL_FONT_DIRS"] ?? "").split(separator: ":").map(String.init)
            + [roots.bundle + "/Fonts"] + roots.shares.flatMap { [$0 + "/fonts", $0 + "/icons"] }
    }

    /// The `.ttf` and `.otf` files in those directories and one level below.
    public static func fontFiles(environment: [String: String] = ProcessInfo.processInfo.environment,
                                 executable: String = CLI.executablePath) -> [String] {
        func items(_ directory: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).map { directory + "/" + $0 }
        }
        func isFont(_ path: String) -> Bool { ["ttf", "otf"].contains((path as NSString).pathExtension.lowercased()) }
        return fontDirectories(environment: environment, executable: executable).flatMap(items)
            .flatMap { isFont($0) ? [$0] : items($0).filter(isFont) }
    }

    /// The directory `name` (`samples`, `starters`) that holds `marker`: the
    /// one the environment's `variable` names, the installed one, or
    /// `Resources/<name>` of the source tree a development build runs from.
    static func library(_ name: String, variable: String, marker: String, environment: [String: String],
                        executable: String = CLI.executablePath) -> String? {
        let roots = roots(executable)
        var candidates = ([roots.bundle] + roots.shares).map { $0 + "/" + name }
        if let directory = environment[variable], !directory.isEmpty { candidates.insert(directory, at: 0) }
        var parent = URL(fileURLWithPath: executable).resolvingSymlinksInPath()
        for _ in 0..<6 {
            parent.deleteLastPathComponent()
            candidates.append(parent.appendingPathComponent("Resources/\(name)").path)
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0 + "/" + marker) }
    }

    /// `parse` of every directory in `directory`, by name, and for each that
    /// isn't valid the reason.
    static func load<T>(_ directory: String, _ parse: (String, String) -> Result<T, SourceError>) -> (items: [T], problems: [String]) {
        var items: [T] = [], problems: [String] = []
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted() {
            let path = directory + "/" + name
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            switch parse(name, path) {
            case .success(let item): items.append(item)
            case .failure(let error): problems.append("\(name): \(error.description)")
            }
        }
        return (items, problems)
    }
}
