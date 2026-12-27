import Foundation

public enum AsyncData {
    /// Convert "06:15 AM" / "07:30 PM" / "06:44:45" to 24h "6:15" / "19:30" (strips seconds)
    static func cleanTime(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let tokens = trimmed.components(separatedBy: " ")
        guard let timePart = tokens.first else { return trimmed }
        let components = timePart.split(separator: ":")
        guard components.count >= 2, var hour = Int(components[0]), let min = Int(components[1]),
              (0...23).contains(hour), (0...59).contains(min)
        else { return trimmed }
        if tokens.count > 1 {
            let ampm = tokens[1].uppercased()
            if ampm == "PM" && hour < 12 { hour += 12 }
            if ampm == "AM" && hour == 12 { hour = 0 }
        }
        return String(format: "%d:%02d", hour, min)
    }

    /// argv for one foyer health request. The URL is a single argument, never
    /// part of a shell string, so a config value can't inject commands.
    public static func foyerHealthArgv(url: String) -> [String] {
        ["foyer-api", "--host", url, "/api/health"]
    }
}
