import Foundation

/// The last connection attempts, kept in the app's Caches folder so a failed one can be looked at later.
/// Read it from a phone with `devicectl device copy from --domain-type appDataContainer`.
enum ConnectionLog {
    private static let url = URL.cachesDirectory.appending(path: "connection.log")
    private static let maxLines = 300

    static func add(_ message: String) {
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        lines.append("\(Date.now.formatted(.iso8601)) \(message)")
        try? lines.suffix(maxLines).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
