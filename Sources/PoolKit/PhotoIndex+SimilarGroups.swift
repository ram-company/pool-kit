@_spi(PoolCLI) import PoolIndex
import PoolLicensingURLSession
@_spi(PoolCLI) public import PoolSearch
@_spi(PoolCLI) import PoolSearchScan
import PoolSources

extension PhotoIndex {
    /// Groups of photos taken close together that look nearly the same: retakes, bursts and copies, for an app that
    /// helps clean a library up. A photo joins a group when it is at least `minimumSimilarity` alike to one of the
    /// group's photos (on the scale of `Match.score`; 0.95 was measured with SigLIP 2) and was taken within `window`
    /// of the group's first photo.
    ///
    /// `query`'s filters choose the photos: every one by default, and without `kinds` neither videos nor screen
    /// recordings. Its texts, similar photo, score floor, order and paging are not read. Photos without a date or a
    /// vector are left out. No model runs: the index's vectors are read once, oldest first. As for a search, photos the
    /// person no longer shares leave the index first and are never grouped, and while the library cannot say what it
    /// shares this throws that source error.
    @concurrent public func similarGroups(
        in query: PhotoQuery = PhotoQuery(), minimumSimilarity: Double = 0.95, window: Duration = .seconds(90),
    ) async throws(PhotoIndexError) -> [SimilarGroup] {
        do throws(QueryError) { try query.requireNoConflicts() } catch { throw .search(.invalidQuery(error)) }
        license.noteUse()
        let store = try await readable()
        var query = query
        if query.kinds.isEmpty { query.kinds = Set(PhotoKind.allCases).subtracting([.video, .screenRecording]) }
        let index = StoreAdapter(store: store)
        // Twice at most: a photo that left the selection while the index was read may have joined others into a group.
        for _ in 0..<2 {
            if case .withheld(let reason) = try await keepReadable(reading: store, writing: nil) { throw .source(reason) }
            let settled = try IndexPeople(store: store, config: config).resolving(index.settled(query))
            var grouping = SimilarGrouping(minimumSimilarity: minimumSimilarity, window: window)
            try index.scanOldestFirst(settled) { photo, vector in
                if Task.isCancelled { throw PhotoIndexError.indexing(.cancelled) }
                guard settled.containsExactly(id: photo.id, location: photo.location) else { return }
                grouping.add(photo, vector: vector)
            }
            let groups = grouping.finish()
            let stillShared = try await self.shared()
            if groups.allSatisfy({ $0.photos.allSatisfy(stillShared) }) { return groups }
        }
        throw .source(.unreadable("The photos the person shares kept changing while they were grouped."))
    }

    /// Whether the person shares a photo now, by what the library says.
    private func shared() async throws(PhotoIndexError) -> @Sendable (PhotoRecord) -> Bool {
        guard let source = config.photoLibrary else { return { _ in true } }
        switch await source.readable() {
        case .all: return { _ in true }
        case .withheld(let reason): throw .source(reason)
        case .only(let ids):
            let library = source.id
            return { $0.source != library || ids.contains($0.id) }
        }
    }
}
