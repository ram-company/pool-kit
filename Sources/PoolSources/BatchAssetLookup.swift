/// The kind of work a pass is about to fetch images for.
package enum PrefetchKind: Sendable {
    case indexing
    case job
}

/// A source that can resolve a page of photo identifiers in one batched call instead of one lookup per photo.
package protocol BatchAssetLookup: AssetSource {
    /// Prefetches handles for `ids` before a page of concurrent loads begins.
    func prefetchAssets(ids: [String], for kind: PrefetchKind) async
    /// Releases any prefetched handles once the pass ends.
    func clearPrefetchedAssets()
}
