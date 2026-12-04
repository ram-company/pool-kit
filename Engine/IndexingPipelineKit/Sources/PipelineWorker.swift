import Foundation

public protocol PipelineWorker: Sendable {
    associatedtype Item: IndexableItem
    associatedtype Output: Sendable

    /// Process a whole claimed batch and return exactly one outcome per input id.
    /// Batching — ANE packing, internal concurrency, or a plain loop — is the
    /// worker's private choice. An id missing from the result is treated by the
    /// queue as a failure.
    func process(_ batch: [ProcessedItem<Item>]) async throws -> [String: PipelineOutcome<Output>]
}
