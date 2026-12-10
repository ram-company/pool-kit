public import CoreGraphics
import Foundation
@_spi(PoolCLI) public import PoolFaces
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) public import PoolSearch
public import PoolSources

extension Indexer {
    public typealias FaceSummary = PoolIndex.FaceSummary

    /// Finds the faces in each still matching `query` with `reader` and stores them with their vectors.
    /// Screenshots are left out unless the query asks for them: their faces are mostly strangers. Photos
    /// `reader`'s model at its revision has read are skipped, so a stopped run picks up where it left off;
    /// a photo the reader could not read now stays unread. Each photo is read at `side` on its short side.
    public func readFaces(
        source: any AssetSource, query: PhotoQuery, reader: any FaceReading, width: Int = 32, side: CGFloat = 1200,
    ) async throws(IndexingError<Failure>) -> FaceSummary {
        try await readFaces(source: source, query: query, reader: reader, width: width, side: side, network: true, pause: nil, heard: nil)
    }

    /// `readFaces(source:query:reader:width:side:)`; without `network` it reads only what is on the device. `pause` is
    /// asked before each photo starts, with the photos left in its page, and a reason ends the run after the photos in
    /// flight, with `paused` set; `heard` hears each photo read or given up on.
    public func readFaces(
        source: any AssetSource, query: PhotoQuery, reader: any FaceReading, width: Int = 32, side: CGFloat = 1200,
        network: Bool, pause: (@Sendable (_ remaining: Int) -> IndexPause?)?, heard: (@Sendable () -> Void)?,
    ) async throws(IndexingError<Failure>) -> FaceSummary {
        let start = ContinuousClock.now
        var read = 0, faces = 0
        var paused: IndexPause?
        guard var scoped = Self.scope(query, to: source) else { return FaceSummary(read: 0, faces: 0, unreadable: 0, duration: .zero, source: nil) }
        if !scoped.kinds.contains(.screenshot) { scoped.excludeScreenshots = true }
        let scope = scoped
        var scheduled = 0, paged = 0
        defer { (source as? any BatchAssetLookup)?.clearPrefetchedAssets() }
        let unreadable = try await runJob(
            // As reading text: iCloud fetches stop scaling at about 12 at once, and the reader takes its own turns.
            width: max(1, width), batch: 32,
            preparePage: { records in await (source as? any BatchAssetLookup)?.prefetchAssets(ids: records.map(\.id), for: .job) },
            // Asked before each photo starts, so a pause stops within the photos in flight; the check samples the device itself.
            shouldStop: pause.map { pause in
                {
                    if paused != nil { return true }
                    defer { scheduled += 1 }
                    paused = pause(max(1, paged - scheduled))
                    return paused != nil
                }
            },
            page: { cursor throws(IndexError) in
                let rows = try store.pendingFaces(scope, source: reader.source, revision: reader.revision, after: cursor, limit: 256)
                let items = rows.filter { scope.containsRegion($0.record) }.map { ($0.rowID, $0.record) }
                (scheduled, paged) = (0, items.count)
                return (items, rows.last?.cursor)
            },
            work: { (record: PhotoRecord) -> Result<[FoundFace], Failure>? in
                defer { heard?() }
                guard let image = await source.jobImage(for: record, side: side, network: network) else { return nil }
                return (try? await reader.faces(in: image)).map { .success($0) }
            },
            save: { answers throws(IndexError) in
                try store.saveFaces(answers.map { ($0.rowID, $0.output) }, source: reader.source, revision: reader.revision)
                read += answers.count
                faces += answers.reduce(0) { $0 + $1.output.count }
                state.send(.readingFaces(read: read, faces: faces))
            },
        )
        return FaceSummary(read: read, faces: faces, unreadable: unreadable, duration: ContinuousClock.now - start, source: reader.source, groups: nil, paused: paused)
    }
}
