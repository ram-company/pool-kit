import os

/// Signposts and log lines for passes and wakes, under `day.pool.kit`, category `indexing`: the intervals
/// Instruments shows, and one line as each starts and ends. Counts of the person's photos stay private.
enum IndexingSignposts {
    static let log = Logger(subsystem: "day.pool.kit", category: "indexing")
    static let signposter = OSSignposter(logger: log)

    /// An interval begun with `begin` and ended with `end`.
    struct Interval {
        fileprivate let name: StaticString
        fileprivate let state: OSSignpostIntervalState
    }

    static func begin(_ name: StaticString) -> Interval {
        Interval(name: name, state: signposter.beginInterval(name, id: signposter.makeSignpostID()))
    }

    static func end(_ interval: Interval) {
        signposter.endInterval(interval.name, interval.state)
    }

    /// Runs `work` inside an interval named for what started it.
    static func interval<T>(_ name: StaticString, _ work: () async -> T) async -> T {
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        defer { signposter.endInterval(name, state) }
        return await work()
    }

    static func started(_ what: StaticString) {
        log.info("\(what, privacy: .public) started")
    }

    /// Shown by default in Console, unlike the info lines: a paused pass embeds nothing more until the pause lifts.
    static func paused(_ pause: IndexPause, left: Int) {
        log.notice("Indexing paused by config.power: \(pause.code, privacy: .public), \(left, privacy: .private) photos left")
    }

    /// The face or text job scored its photos once, to download the likely ones first.
    static func likelyScored(_ count: Int, in duration: Duration) {
        let milliseconds = Int(duration / .milliseconds(1))
        log.notice("Likely order: scored \(count, privacy: .private) photos in \(milliseconds, privacy: .public) ms")
    }

    /// A pass leaves the faces owed while the face model is not installed: they are read once it is.
    static func facesOwed() {
        log.notice("Faces owed: the face model is not installed yet")
    }

    static func ended(_ what: StaticString, _ result: Result<IndexSummary, PhotoIndexError>) {
        switch result {
        case .success(let summary):
            if let pause = summary.paused {
                log.info("\(what, privacy: .public) paused: \(pause.code, privacy: .public), embedded \(summary.embedded, privacy: .private)")
            } else {
                log.info("\(what, privacy: .public) finished: embedded \(summary.embedded, privacy: .private), \(summary.progress.remaining, privacy: .private) left")
            }
        case .failure(let error):
            log.info("\(what, privacy: .public) ended: \(error.code, privacy: .public)")
        }
    }
}
