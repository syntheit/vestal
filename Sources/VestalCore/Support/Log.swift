import Foundation

/// To the system log (stderr on Linux). The message is an argument, never
/// the format: it may quote config values containing `%`.
func vestalLog(_ message: String) {
    NSLog("%@", "[vestal] " + message)
}
