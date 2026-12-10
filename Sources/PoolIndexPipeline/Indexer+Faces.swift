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
    /// asked with the page's count before each page of 32, and a reason ends the run after the photos in flight, with `paused` set; `heard` hears
    /// each photo read or given up on.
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
        defer { (source as? any BatchAssetLookup)?.clearPrefetchedAssets() }
        var scheduled = 0
        let unreadable = try await runJob(
            // As reading text: iCloud fetches stop scaling at about 12 at once, and the reader takes its own turns.
            width: max(1, width), batch: 32,
            shouldStop: pause.map { pause in
                {
                    if paused != nil { return true }
                    scheduled += 1
                    // Checked every 32 photos scheduled so pauses stop promptly without draining the task group every 32 items.
                    guard scheduled > 1, (scheduled - 1).isMultiple(of: 32) else { return false }
                    if let reason = pause(32) {
                        paused = reason
                        return true
                    }
                    return false
                }
            },
            preparePage: { records in await (source as? any BatchAssetLookup)?.prefetchAssets(ids: records.map(\.id), for: .job) },
            page: { cursor throws(IndexError) in
                scheduled = 0
                let rows = try store.pendingFaces(scope, source: reader.source, revision: reader.revision, after: cursor, limit: 256)
                if !rows.isEmpty, let reason = pause?(rows.count) {
                    paused = reason
                    return ([], nil)
                }
                return (rows.filter { scope.containsRegion($0.record) }.map { ($0.rowID, $0.record) }, rows.last?.cursor)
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
