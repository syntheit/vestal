import Foundation

public enum LocalHost {
    /// This machine's hostname up to the first dot ("swift" for
    /// "swift.local"). gethostname, not ProcessInfo.hostName, which can wait
    /// on DNS.
    public static let shortName: String = {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "localhost" }
        let full = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let short = full.split(separator: ".").first.map(String.init) ?? ""
        return short.isEmpty ? "localhost" : short
    }()
}
