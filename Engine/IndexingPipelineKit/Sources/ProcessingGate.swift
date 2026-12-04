import Foundation

/// An optional readiness gate for an `IndexingQueue`. When closed, the queue
/// stops claiming and resumes when `readinessChanges` fires — e.g. the uploader
/// gates on network reachability.
public nonisolated protocol ProcessingGate: Sendable {
    func isOpen() async -> Bool
    func readinessChanges() -> AsyncStream<Void>
}
