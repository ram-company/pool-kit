import Foundation

// MARK: - SearchResourceReleasing

public protocol SearchResourceReleasing: Sendable {
    /// Loads + warms the text query encoder ahead of an imminent search, so the
    /// first query doesn't pay the load/warm-up on the critical path. Safe to
    /// call eagerly on search open regardless of indexing state; the load
    /// coalesces with any in-flight prepare and is idempotent once loaded.
    func preloadTextSearchModel() async throws

    func releaseTextSearchResources() async
}
