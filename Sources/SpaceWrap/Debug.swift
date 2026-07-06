import Foundation

// MARK: - Debug logging
//
// Gated behind the SPACEWRAP_DEBUG environment variable (default OFF). When set
// to "1"/"true"/"yes", diagnostic lines are emitted via NSLog (which also goes
// to stderr, so `SPACEWRAP_DEBUG=1 ./SpaceWrap.app/Contents/MacOS/SpaceWrap`
// prints them directly to the terminal). Kept extremely cheap when disabled:
// the flag is read once at startup and each call short-circuits on a Bool.

enum Debug {
    /// Read once at process start. Enable with SPACEWRAP_DEBUG=1.
    static let enabled: Bool = {
        guard let v = ProcessInfo.processInfo.environment["SPACEWRAP_DEBUG"]?.lowercased() else {
            return false
        }
        return v == "1" || v == "true" || v == "yes"
    }()

    /// Log a line only when debug is enabled. `@autoclosure` so the string is
    /// never built in the common (disabled) case.
    static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        NSLog("[SpaceWrap] %@", message())
    }
}
