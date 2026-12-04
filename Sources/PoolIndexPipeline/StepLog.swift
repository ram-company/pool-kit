import Darwin
import os

/// How long each step of a pass takes, under `day.pool.kit`, category `indexing`: a line per step, to tell
/// where a slow listing spends its time on a device. Counts of the person's photos stay out of it.
enum StepLog {
    static let log = Logger(subsystem: "day.pool.kit", category: "indexing")

    /// The priority a pass runs at, which decides how much time the system gives it in the background.
    static func pass() {
        log.info("Pass runs at priority \(Task.currentPriority.rawValue, privacy: .public), QoS \(qos_class_self().rawValue, privacy: .public)")
    }

    static func timed<T, E: Error>(_ step: StaticString, _ work: () throws(E) -> T) throws(E) -> T {
        let start = ContinuousClock.now
        defer { ended(step, since: start) }
        return try work()
    }

    static func timed<T, E: Error>(_ step: StaticString, _ work: () async throws(E) -> T) async throws(E) -> T {
        let start = ContinuousClock.now
        defer { ended(step, since: start) }
        return try await work()
    }

    private static func ended(_ step: StaticString, since start: ContinuousClock.Instant) {
        let elapsed = (ContinuousClock.now - start).components
        let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        log.info("\(step, privacy: .public) took \(milliseconds, privacy: .public) ms")
    }
}
