public import Foundation

/// What one drain did, from its first claim until the queue went idle or stopped.
public nonisolated struct DrainSummary: Sendable, Equatable {

    // MARK: Types

    public enum End: String, Sendable {
        case idle
        case stopped
        case deadline
        case gateClosed
        /// The store could not claim more work, so claimable rows may remain.
        case claimFailed
    }

    // MARK: Computed Properties

    public var deferredCount: Int {
        deferred.values.reduce(0, +)
    }

    public var duration: TimeInterval {
        endedAt.timeIntervalSince(startedAt)
    }

    // MARK: Properties

    public let label: String
    public let owner: String
    public let startedAt: Date
    public internal(set) var endedAt: Date
    public internal(set) var end = End.idle
    public internal(set) var claimed = 0
    public internal(set) var succeeded = 0
    /// Attempts that failed and may be retried after backoff.
    public internal(set) var failed = 0
    public internal(set) var terminalFailed = 0
    public internal(set) var deferred = [String: Int]()

    // MARK: Lifecycle

    init(label: String, owner: String, startedAt: Date) {
        self.label = label
        self.owner = owner
        self.startedAt = startedAt
        endedAt = startedAt
    }
}
