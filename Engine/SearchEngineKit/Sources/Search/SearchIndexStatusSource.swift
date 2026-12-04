public import IndexingPipelineKit

// MARK: - SearchIndexStatusSource

public protocol SearchIndexStatusSource: Sendable {
    var currentStatusSnapshot: IndexStatus { get }
    var statusUpdates: AsyncThrowingStream<IndexStatus, any Error> { get }
}
