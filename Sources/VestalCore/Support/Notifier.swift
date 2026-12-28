import Foundation

/// Shows a desktop notification. Called with a lock held: it must not block.
public typealias Notifier = @Sendable (_ title: String, _ body: String) -> Void

public enum DesktopNotification {
    /// The program that shows one, and its arguments up to the two texts.
    static func argv(on platform: ConfigPlatform) -> [String] {
        switch platform {
        case .linux: return ["notify-send", "--app-name=vestal"]
        case .macos:
            return ["osascript", "-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)",
                    "-e", "end run"]
        }
    }

    /// Through that program; the log says why when it fails.
    public static let send: Notifier = { title, body in
        let argv = argv(on: .current)
        Task.detached {
            do {
                guard let failure = try await CommandRunner.run(argv + [title, body]).failure(of: argv[0]) else { return }
                vestalLog("notification: \(failure)")
            } catch {
                vestalLog("notification: \(error)")
            }
        }
    }
}
