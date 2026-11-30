import Foundation
import os

/// Timings for the "opening a mail" path, content-free (step name + milliseconds). Read with:
/// `log show --last 5m --predicate 'subsystem == "ai.niivo.mail" AND category == "perf"'`
public enum PerfLog {
    static let logger = Logger(subsystem: "ai.niivo.mail", category: "perf")
    public static func log(_ step: StaticString, since t0: Date) {
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        logger.notice("\(step, privacy: .public) \(ms, privacy: .public) ms")
    }

    /// Content-free counters (step name + integers only).
    public static func count(_ step: StaticString, _ values: [Int]) {
        let v = values.map(String.init).joined(separator: " ")
        logger.notice("\(step, privacy: .public) \(v, privacy: .public)")
    }

    nonisolated(unsafe) private static var watching = false
    /// NO-BEACHBALL: a background thread pings the main queue every 100 ms and logs `main.stall N ms` whenever the main
    /// thread took longer than `threshold` to answer, so a hang shows up next to the step timings around it.
    public static func startStallWatch(threshold: TimeInterval = 0.25) {
        guard !watching else { return }
        watching = true
        let t = Thread {
            while true {
                let sem = DispatchSemaphore(value: 0), t0 = Date()
                DispatchQueue.main.async { sem.signal() }
                sem.wait()
                let d = Date().timeIntervalSince(t0)
                if d >= threshold { logger.notice("main.stall \(Int(d * 1000), privacy: .public) ms") }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        t.qualityOfService = .utility
        t.name = "niivo.stallwatch"
        t.start()
    }
}
