public import Foundation

public protocol IndexableItemRowStore: Sendable {
    associatedtype Item: IndexableItem

    /// Reconcile the full incoming set against persisted state in ONE write
    /// transaction: rows no longer in `incoming` are deleted, and new / changed /
    /// failed / stale-signature rows are (re)queued as pending. Computing the diff
    /// inside the write removes the read-then-write race with the queue.
    func reconcile(incoming: [Item],
                   scopeID: String,
                   processingSignature: String,
                   at currentDate: Date) async throws

    func claimBatch(limit: Int,
                    owner: String,
                    leaseExpiresAt: Date,
                    scopeID: String,
                    processingSignature: String,
                    at currentDate: Date) async throws -> [ClaimedRow]

    /// Compare-and-set lease heartbeat for long-running work. Implementations only
    /// extend rows that are still processing under the same owner.
    func renewLease(rowID: String,
                    owner: String,
                    leaseExpiresAt: Date,
                    at currentDate: Date) async throws

    /// Compare-and-set: applies only if the row is still `.processing` and owned
    /// by `owner` (so a reconcile that re-pended the row mid-flight wins).
    func markReady(rowID: String,
                   owner: String,
                   contentSignature: String,
                   at currentDate: Date) async throws

    /// Compare-and-set as above; increments `attemptCount`. `nextAttemptAt == nil`
    /// transitions to `.failed`, otherwise back to `.pending` for a later retry.
    func markFailed(rowID: String,
                    owner: String,
                    reason: String,
                    nextAttemptAt: Date?,
                    at currentDate: Date) async throws

    /// Compare-and-set as above; returns the row to `.pending` without burning an
    /// attempt.
    func releaseLease(rowID: String, owner: String, at currentDate: Date) async throws

    /// The soonest future `nextAttemptAt` among waiting rows, used to schedule a
    /// backoff wake. `nil` when nothing is waiting on a timer.
    func earliestNextAttempt(scopeID: String, processingSignature: String) async throws -> Date?

    func pendingChanges(scopeID: String, processingSignature: String) async -> AsyncStream<Void>

    func statusUpdates(scopeID: String, processingSignature: String) async -> AsyncThrowingStream<IndexStatus, any Error>
}
