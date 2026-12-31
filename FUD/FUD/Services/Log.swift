import Foundation
import os

// Unified logging. This used to be a hand-rolled file logger in
// ~/Library/Logs/FUD with its own rotation, a "verbose" switch in the UI and a
// button to reveal the file - all of which the system already does better:
//
//   log stream --predicate 'subsystem == "com.duckyouryan.FUD"' --level debug
//   log show   --predicate 'subsystem == "com.duckyouryan.FUD"' --last 10m
//
// or Console.app. Level filtering is now the caller's business, not a flag we
// carry: `.debug` is not persisted unless something is actively streaming or
// collecting, which is what makes per-frame telemetry affordable at 60 fps.
nonisolated enum Log {
    private static let log = Logger(subsystem: "com.duckyouryan.FUD", category: "server")

    /// Per-frame / per-second telemetry: stats packets, PINGs, discovery
    /// broadcasts. At 60 fps with two devices this was ~92% of the old file.
    static func trace(_ m: @autoclosure () -> String) {
        // The message is only built when something is actually collecting
        // debug output. os.Logger would do this itself, but only for an
        // escaping autoclosure - and making this one escaping would force
        // explicit `self.` on every call site that interpolates a property.
        guard log.isEnabled(type: .debug) else { return }
        let s = m()
        log.debug("\(s, privacy: .public)")
    }
    /// Diagnostics worth having while chasing a problem, but still per-event
    /// rather than per-frame (connect/disconnect detail, HTTP round-trips).
    static func debug(_ m: @autoclosure () -> String) {
        guard log.isEnabled(type: .debug) else { return }
        let s = m()
        log.debug("\(s, privacy: .public)")
    }
    static func info(_ m: @autoclosure () -> String) {
        let s = m()
        log.info("\(s, privacy: .public)")
    }
    static func warn(_ m: @autoclosure () -> String) {
        let s = m()
        log.warning("\(s, privacy: .public)")
    }
    static func error(_ m: @autoclosure () -> String) {
        let s = m()
        log.error("\(s, privacy: .public)")
    }
}
