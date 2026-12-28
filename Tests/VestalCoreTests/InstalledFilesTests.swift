import Foundation
@testable import VestalCore
import XCTest

final class InstalledFilesTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        root = try makeTemporaryDirectory().resolvingSymlinksInPath().path
    }

    /// Creates `path` under the root and returns it whole.
    @discardableResult
    private func file(_ path: String) throws -> String {
        let url = URL(fileURLWithPath: root + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: url)
        return url.path
    }

    private func library(_ executable: String, _ environment: [String: String] = [:]) -> String? {
        InstalledFiles.library("samples", variable: "DIR", marker: "one/sample.json", environment: environment,
                               executable: root + "/" + executable)
    }

    func testALibraryIsFoundInEveryLayout() throws {
        try file("nix/share/vestal/samples/one/sample.json")
        XCTAssertEqual(library("nix/bin/vestal"), root + "/nix/share/vestal/samples")
        XCTAssertEqual(library("nix/libexec/vestal/vestal"), root + "/nix/share/vestal/samples")
        try file("Vestal.app/Contents/Resources/samples/one/sample.json")
        XCTAssertEqual(library("Vestal.app/Contents/MacOS/vestal"), root + "/Vestal.app/Contents/Resources/samples")
        try file("source/Resources/samples/one/sample.json")
        XCTAssertEqual(library("source/.build/x86_64/debug/vestal"), root + "/source/Resources/samples")
        try file("other/one/sample.json")
        XCTAssertEqual(library("nix/bin/vestal", ["DIR": root + "/other"]), root + "/other", "the variable comes first")
        XCTAssertEqual(library("nix/bin/vestal", ["DIR": root + "/empty"]), root + "/nix/share/vestal/samples")
        XCTAssertNil(library("nowhere/bin/vestal"))
    }

    func testTheExecutableMayBeALink() throws {
        let binary = try file("nix/bin/vestal")
        try file("nix/share/vestal/samples/one/sample.json")
        try FileManager.default.createDirectory(atPath: root + "/profile", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root + "/profile/vestal", withDestinationPath: binary)
        XCTAssertEqual(library("profile/vestal"), root + "/nix/share/vestal/samples")
    }

    /// `vestal capabilities` names the icon fonts among those the UIs load.
    func testCapabilitiesListsTheFontsTheUILoads() throws {
        func icons(_ executable: String, _ environment: [String: String] = [:]) throws -> [String] {
            let host = CapabilitiesCommand.Host(os: "linux", ui: nil, screenshot: .init(false, ""), hotkey: .init(false, ""),
                                                platform: SourcePlatform())
            let output = CapabilitiesCommand.run(["--json"], host: host, environment: environment, home: root,
                                                 client: { _ in throw IPCError.notRunning(path: "/x") }, executable: executable)
            guard case .success(let report) = AnyJSON.parse(Data(output.stdout.utf8)) else { return [] }
            let listed = report.objectValue?["icons"]?.objectValue?["fonts"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let loaded = InstalledFiles.fontFiles(environment: environment, executable: executable)
            XCTAssertTrue(Set(listed).isSubset(of: loaded), "\(listed) of \(loaded)")
            return listed
        }
        let installed = try ["Phosphor.ttf", "Phosphor-Fill.ttf"].map { try file("nix/share/vestal/icons/" + $0) }
        let family = try file("nix/share/vestal/fonts/geist/Geist.otf")
        try file("nix/share/vestal/fonts/geist/LICENSE")
        let binary = root + "/nix/bin/vestal"
        XCTAssertEqual(try icons(binary), installed)
        XCTAssertEqual(Set(InstalledFiles.fontFiles(environment: [:], executable: binary)), Set(installed + [family]))

        let bundled = try ["Phosphor.ttf", "Phosphor-Fill.ttf"].map { try file("Vestal.app/Contents/Resources/Fonts/" + $0) }
        XCTAssertEqual(try icons(root + "/Vestal.app/Contents/MacOS/vestal"), bundled)

        let own = try file("own/icons/Phosphor.ttf")
        XCTAssertEqual(try icons(binary, ["VESTAL_FONT_DIRS": root + "/none:" + root + "/own"]), [own, installed[1]],
                       "the variable's first, one level down too, then the installed ones")
        XCTAssertEqual(try icons(root + "/nowhere/bin/vestal"), [])
    }
}
