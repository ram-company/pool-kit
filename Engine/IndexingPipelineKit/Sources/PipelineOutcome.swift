import Foundation

/// The terminal result the queue records for one claimed item. `Output` is the
/// domain-specific success payload — `Void` when the worker persists its own
/// artifacts (E5, SigLIP), or a value a coordinator surfaces (upload metadata).
public nonisolated enum PipelineOutcome<Output: Sendable>: Sendable {
    case success(Output)
    case failure(reason: String)
    /// A policy or input failure that cannot recover by retrying the same item.
    case terminalFailure(reason: String)
    /// A terminal failure the worker already persisted in a store-specific form;
    /// the queue leaves the row alone and only counts it.
    case recordedTerminalFailure(reason: String)
    /// Release the lease without burning a retry attempt — a transient gate such
    /// as background-GPU denial — so the item is retried on the next drain.
    /// `reason` groups deferrals in the drain summary.
    case deferred(reason: String)
}
