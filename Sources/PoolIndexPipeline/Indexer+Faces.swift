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
        try await readFaces(
            source: source, query: query, reader: reader, width: width, side: side, network: network, pause: pause, heard: heard, alsoText: false,
            likely: nil,
        ).faces
    }

    /// The face job. With `network`, the stills are read a run of `jobRun` unread ones at a time, newest run first; in each, photos on
    /// the device are read first and the ones only in iCloud after, so a library whose newest photos are on the device has
    /// their faces before the first download, and its old photos on the device wait for the recent ones in iCloud. With `alsoText`, each photo whose
    /// text is unread has it read from the same picture, so a photo only in iCloud is downloaded once for both. With
    /// `likely`, the downloads go in the order of the scores it gives the photos left for them (`likelyFirst`). With `oldest`,
    /// only stills at that place in the newest-first order or newer are read (`oldest(ofNewest:in:_:)` over `faceScope`).
    package func readFaces(
        source: any AssetSource, query: PhotoQuery, reader: any FaceReading, width: Int, side: CGFloat,
        network: Bool, pause: (@Sendable (_ remaining: Int) -> IndexPause?)?, heard: (@Sendable () -> Void)?, alsoText: Bool,
        likely: Likely?, through oldest: PendingCursor? = nil,
    ) async throws(IndexingError<Failure>) -> (faces: FaceSummary, textRead: Int) {
        let start = ContinuousClock.now
        var read = 0, faces = 0, textRead = 0, unreadable = 0
        var paused: IndexPause?
        guard let scope = Self.faceScope(query, to: source) else { return (FaceSummary(read: 0, faces: 0, unreadable: 0, duration: .zero, source: nil), 0) }
        let textReader = text
        let turns = WorkQueue<Void>()
        for _ in 0..<Self.textReaders(cores: ProcessInfo.processInfo.activeProcessorCount, availableMemory: Self.availableMemory) { turns.push(()) }
        defer { (source as? any BatchAssetLookup)?.clearPrefetchedAssets() }
        let unread = { [store] (cursor: PendingCursor?) throws(IndexError) in
            try store.pendingFaces(scope, source: reader.source, revision: reader.revision, after: cursor, limit: 256)
        }
        try await runs(of: scope, through: oldest, downloading: network, pending: unread) { (run: Run) async throws(IndexingError<Failure>) in
            func pending(after cursor: PendingCursor?) throws(IndexError) -> (rows: [(rowID: Int64, record: PhotoRecord)], last: PendingCursor?) {
                let (rows, last) = Self.through(
                    run.through, try store.pendingFaces(scope, source: reader.source, revision: reader.revision, after: cursor ?? run.after, limit: 256))
                return (rows.filter { scope.containsRegion($0.record) }.map { ($0.rowID, $0.record) }, last)
            }
            var left = 0
            for downloads in network ? [false, true] : [false] {
                var scheduled = 0, paged = 0
                // The downloads go in a fixed order made once, so photos read meanwhile cannot shift the pages.
                var plan: [(rowID: Int64, record: PhotoRecord)]?
                if downloads, let likely {
                    // Not when the power setting says stop: neither the plan nor the scoring runs on a hot device.
                    if let pause, let reason = pause(1) {
                        paused = reason
                        break
                    }
                    let candidates = try allPending(pending)
                    let scores = candidates.isEmpty ? nil : await likely(candidates.map(\.record))
                    plan = Self.likelyFirst(candidates) { scores?[$0.id] }
                }
                left = try await runJob(
                    // As reading text: iCloud fetches stop scaling at about 12 at once, and the reader takes its own turns.
                    width: max(1, width), batch: 32,
                    preparePage: { items in await (source as? any BatchAssetLookup)?.prefetchAssets(ids: items.map(\.record.id), for: .job) },
                    // Asked before each photo starts, so a pause stops within the photos in flight; the check samples the device itself.
                    shouldStop: pause.map { pause in
                        {
                            if paused != nil { return true }
                            defer { scheduled += 1 }
                            paused = pause(max(1, paged - scheduled))
                            return paused != nil
                        }
                    },
                    page: { (cursor: JobCursor?) throws(IndexError) in
                        let (kept, next) = try Self.page(plan, after: cursor, pending)
                        let unreadText = alsoText ? try store.unreadText(among: kept.map(\.rowID)) : []
                        (scheduled, paged) = (0, kept.count)
                        return (kept.map { ($0.rowID, FaceJobItem(record: $0.record, readsText: unreadText.contains($0.rowID))) }, next)
                    },
                    work: { (item: FaceJobItem) -> Result<(faces: [FoundFace], text: String?), Failure>? in
                        defer { heard?() }
                        // The text reader's size when it asks for more than the face reader.
                        let size = item.readsText ? max(side, textReader.shortSide) : side
                        guard let image = await source.jobImage(for: item.record, side: size, network: downloads) else { return nil }
                        guard let found = try? await reader.faces(in: image) else { return nil }
                        guard item.readsText, await turns.next() != nil else { return .success((found, nil)) }
                        defer { turns.push(()) }
                        return .success((found, await textReader.text(in: image)))
                    },
                    save: { answers throws(IndexError) in
                        // Text first: a stop between the two leaves the faces pending, so the next face run reads both again.
                        let texts = answers.compactMap { answer in answer.output.text.map { (answer.rowID, $0) } }
                        if !texts.isEmpty { try store.saveText(texts) }
                        try store.saveFaces(answers.map { ($0.rowID, $0.output.faces) }, source: reader.source, revision: reader.revision)
                        read += answers.count
                        faces += answers.reduce(0) { $0 + $1.output.faces.count }
                        textRead += texts.count
                        state.send(.readingFaces(read: read, faces: faces))
                    },
                )
                if paused != nil { break }
            }
            unreadable += left
            return paused == nil
        }
        let summary = FaceSummary(read: read, faces: faces, unreadable: unreadable, duration: ContinuousClock.now - start, source: reader.source, groups: nil, paused: paused)
        return (summary, textRead)
    }
}

extension Indexer {
    /// The face job's query for one source: `scope(_:to:)`, without screenshots unless the query asks for them.
    package static func faceScope(_ query: PhotoQuery, to source: any AssetSource) -> PhotoQuery? {
        guard var scoped = scope(query, to: source) else { return nil }
        if !scoped.kinds.contains(.screenshot) { scoped.excludeScreenshots = true }
        return scoped
    }
}

/// A photo the face job reads, and whether its text is read from the same picture.
struct FaceJobItem: Sendable {
    let record: PhotoRecord
    let readsText: Bool
}
