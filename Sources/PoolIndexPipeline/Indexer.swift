internal import AsyncAlgorithms
import CoreGraphics
import Foundation
@_spi(PoolCLI) public import PoolCategories
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) public import PoolModels
@_spi(PoolCLI) import PoolPlaces
public import PoolSearch
@_spi(PoolCLI) public import PoolSources
import Synchronization
#if os(iOS) || os(visionOS)
import os
#endif

/// Indexing as a streaming pipeline, so the encoder never waits on the slowest download:
/// a feeder walks pending photos newest first; a local lane reads thumbnails on the Mac in
/// milliseconds and hands misses to a remote lane that fetches from iCloud in about two seconds;
/// a collector batches whatever arrives and feeds one encoder per compute unit. Images cross every
/// stage through rendezvous channels, so at most one image per worker is held in memory. Each
/// batch commits on its own, so a kill loses at most one batch and the next run resumes.
/// `Failure` is what the backend, the place names and a job's work throw: `IndexingError.failed`.
@_spi(PoolCLI) public final class Indexer<Failure: Error>: Sendable {
    public typealias Options = IndexOptions
    public typealias Job = IndexJob

    public let store: any IndexStore<IndexError>
    let state = StateStream(IndexStatus.idle)
    private let embedding: any EmbeddingBackend<Failure>
    let text: any TextReading
    private let places: any PlaceLookupLoading<Failure>
    private static var page: Int { 1024 }

    public init(store: any IndexStore<IndexError>, embedding: any EmbeddingBackend<Failure>, text: any TextReading, places: any PlaceLookupLoading<Failure>) {
        self.store = store
        self.embedding = embedding
        self.text = text
        self.places = places
    }

    public var status: IndexStatus { state.value }

    public var updates: AsyncStream<IndexStatus> { state.stream() }

    /// Tells `updates` how a job the host runs through `runJob` is going.
    public func publish(_ status: IndexStatus) {
        state.send(status)
    }

    /// A photo's one image, or a video's frames: always embedded and committed together.
    private struct Unit: Sendable {
        let rowID: Int64
        /// The pixels' signature when the photo was handed to a lane.
        let signature: String
        let frames: [(time: Double?, image: CGImage)]
    }

    private struct Counters {
        var embedded = 0, failed = 0, unavailable = 0, timedOut = 0, fromLocal = 0, fromRemote = 0, scheduled = 0
        /// Photos stored as failures because no lane could load them: they leave nothing to embed.
        var unloadable = 0
    }

    /// Everything a pass reads from a source, read before anything is removed or a change position is saved: a
    /// source that stalls partway never shrinks the index.
    private struct Listing: Sendable {
        let photos: PhotoRead
        let people: [PhotoAlbum]?
        let albums: [PhotoAlbum]
        let named: [NamedFace]?
    }

    /// Every photo with where the source's history stood just before they were listed, or only what changed.
    private enum PhotoRead: Sendable {
        case all([PhotoRecord], position: Data?)
        case changes(SourceChanges)
    }

    /// What listing and saving the library did.
    private struct Library: Sendable {
        var sync = [String: SyncSummary]()
        var notAnswering = [String]()
    }

    /// What the lanes and encoders did.
    private struct Embedded: Sendable {
        var counters = Counters()
        var encoders = 0
        var duration = Duration.zero
        var paused: IndexPause?
    }

    /// The pass's status as two tellers give it: once the embedding has spoken, the library beside it stays silent,
    /// so a status never goes back from the embedding to the listing.
    private final class StatusGate: Sendable {
        private let state: StateStream<IndexStatus>
        private let embedding = Mutex(false)

        init(_ state: StateStream<IndexStatus>) {
            self.state = state
        }

        func library(_ status: IndexStatus) {
            embedding.withLock { if !$0 { state.send(status) } }
        }

        func embedding(_ status: IndexStatus) {
            embedding.withLock {
                $0 = true
                state.send(status)
            }
        }
    }

    /// The rows a pass has handed to its lanes, so none is handed over twice.
    private final class Scheduled: Sendable {
        let rows = Mutex(Set<Int64>())
    }

    /// What a source's first listing and the lanes that embed beside it share: the listing hands its photos to the index
    /// as it reads them and says so here, and the lanes wait here once they have caught up with it.
    private final class EarlyListing: Sendable {
        /// The sources whose listing is handed over as it is read; only their photos are embedded until it ends.
        let sources: Set<String>
        let scheduled = Scheduled()

        private struct State {
            var generation = 0
            var closed = false
            var waiters = [Int: CheckedContinuation<Void, Never>]()
            var nextWaiter = 0
        }

        private let state = Mutex(State())

        /// What the listing's writes and the lanes' writes agree on, held across the index's writes of both sides.
        private struct Settling {
            /// Rows whose pixels the listing found changed, with their signature now: a vector or a failure made from
            /// the pixels before is never saved after the listing dropped what was read from them.
            var repixeled = [Int64: String]()
            /// The pass has let go of the listing: a run it hands over after that is not written.
            var closed = false
        }

        private let settling = Mutex(Settling())

        init(sources: Set<String>) {
            self.sources = sources
        }

        var isClosed: Bool { state.withLock { $0.closed } }
        var generation: Int { state.withLock { $0.generation } }

        /// Settles a run of listed photos in the index, then lets the lanes know there is more.
        func settle(_ records: [PhotoRecord], source: String, reach: ListingReach.Open?, in store: any IndexStore<IndexError>) throws(IndexError) -> ListedSummary {
            let summary = try settling.withLock { settling throws(IndexError) in
                // A listing a stop left behind reads on for a moment; the pass no longer holds the index for it.
                guard !settling.closed else { return ListedSummary() }
                let summary = try store.addListed(records, source: source, reach: reach)
                settling.repixeled.merge(summary.repixeled) { _, now in now }
                return summary
            }
            // Dropped from the lanes' hands, the photo is handed over again with its pixels of now.
            if !summary.repixeled.isEmpty { scheduled.rows.withLock { $0.subtract(summary.repixeled.keys) } }
            wake { $0.generation += 1 }
            return summary
        }

        /// Saves the vectors and failures of the rows whose pixels are still the ones they were made from, and gives
        /// `counted` how many of each before another write or `betweenSaves` gets in.
        func save(
            _ vectors: [(rowID: Int64, vector: [Float], signature: String)], failures: [(rowID: Int64, reason: String, signature: String)],
            in store: any IndexStore<IndexError>, counted: (_ vectors: Int, _ failures: Int) -> Void,
        ) throws(IndexError) {
            try settling.withLock { settling throws(IndexError) in
                let vectors = vectors.filter { vector in settling.repixeled[vector.rowID].map { $0 == vector.signature } ?? true }
                let failures = failures.filter { failure in settling.repixeled[failure.rowID].map { $0 == failure.signature } ?? true }
                try store.saveEmbeddings(vectors.map { ($0.rowID, $0.vector) }, failures: failures.map { ($0.rowID, $0.reason) })
                counted(vectors.count, failures.count)
            }
        }

        /// Runs `read` while no write of the lanes is between its save and its count.
        func betweenSaves<T: Sendable>(_ read: () -> T) -> T {
            settling.withLock { _ in read() }
        }

        /// Runs `write` for a row unless the listing has found its pixels changed since `signature`, and says whether it ran.
        func unlessRepixeled(_ rowID: Int64, signature: String, _ write: () throws(IndexError) -> Void) throws(IndexError) -> Bool {
            try settling.withLock { settling throws(IndexError) in
                guard settling.repixeled[rowID].map({ $0 == signature }) ?? true else { return false }
                try write()
                return true
            }
        }

        /// The listing is saved, or has failed, or the pass was stopped: nothing more arrives, and nothing more of it is written.
        func close() {
            // Waits out a run being written, so none is written once the pass has let go of the index.
            settling.withLock { $0.closed = true }
            wake { $0.closed = true }
        }

        /// Returns once the listing has ended, or the caller is cancelled.
        func ended() async {
            var seen = generation
            while let next = await arrival(after: seen) { seen = next }
        }

        private func wake(_ change: (inout State) -> Void) {
            let waiters = state.withLock { state in
                change(&state)
                defer { state.waiters = [:] }
                return Array(state.waiters.values)
            }
            for waiter in waiters { waiter.resume() }
        }

        /// Waits until photos arrived after arrival `seen`, and gives the arrival's number; nil once the listing has
        /// ended with none since, or the caller is cancelled.
        func arrival(after seen: Int) async -> Int? {
            let id = state.withLock { state in
                defer { state.nextWaiter += 1 }
                return state.nextWaiter
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let waits = state.withLock { state in
                        guard state.generation <= seen, !state.closed, !Task.isCancelled else { return false }
                        state.waiters[id] = continuation
                        return true
                    }
                    if !waits { continuation.resume() }
                }
            } onCancel: {
                state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
            }
            return state.withLock { $0.generation > seen ? $0.generation : nil }
        }
    }

    /// How far a listing that reads newest first has got: the oldest date it has read, for as long as no photo came
    /// newer than the one before it.
    private struct Reach {
        private var after: Date?
        private var ordered = true

        mutating func advanced(by chunk: ListingChunk) -> Date? {
            guard !chunk.isAhead, ordered else { return after }
            for record in chunk.records {
                guard let date = record.creationDate else { continue }
                if let after, date > after {
                    (ordered, self.after) = (false, nil)
                    return nil
                }
                after = date
            }
            return after
        }
    }

    /// How far the listing of a library is, for a library every source of which counts its photos ahead.
    private final class ListingTally: Sendable {
        private struct Counts {
            var source = 0, before = 0, listed = 0, total: Int
            /// Where the source before this one began, for a listing read again.
            var previous = 0
        }

        private let counts: Mutex<Counts>
        private let ahead: [Int]
        private let say: @Sendable (IndexStatus) -> Void

        private init(ahead: [Int], say: @escaping @Sendable (IndexStatus) -> Void) {
            self.ahead = ahead
            self.say = say
            counts = Mutex(Counts(total: ahead.reduce(0, +)))
        }

        /// Nil unless every source counts ahead; else sends the first count.
        /// A count that does not answer within `limit` gives no tally, so the listing is not held behind it.
        static func counting(_ sources: [any AssetSource], say: @escaping @Sendable (IndexStatus) -> Void, within limit: Duration) async -> ListingTally? {
            let counted = sources.compactMap { $0 as? any CountedListing }
            guard !counted.isEmpty, counted.count == sources.count else { return nil }
            let deadline = ContinuousClock.now + limit
            var ahead = [Int]()
            for source in counted {
                guard let count = await Indexer.unlessCancelled(within: deadline - .now, { await source.listingCount() }) else { return nil }
                ahead.append(count)
            }
            let tally = ListingTally(ahead: ahead, say: say)
            tally.send { _ in true }
            return tally
        }

        /// What source `index` counted ahead.
        func counted(source index: Int) -> Int? {
            ahead.indices.contains(index) ? ahead[index] : nil
        }

        /// The source being listed has named `count` photos so far.
        func listed(_ count: Int) {
            send { counts in
                counts.listed = counts.before + count
                return true
            }
        }

        /// Source `index` has listed its photos, `count` of them, or its count ahead when it cannot say; once a source.
        func finished(source index: Int, count: Int?) {
            send { [ahead] counts in
                guard counts.source == index else { return false }
                counts.listed = counts.before + (count ?? ahead[min(index, ahead.count - 1)])
                counts.previous = counts.before
                counts.before = counts.listed
                counts.source += 1
                return true
            }
        }

        /// Source `index` lists its photos again from the start, after the index refused its changes.
        func again(source index: Int) {
            send { counts in
                guard counts.source == index + 1 else { return false }
                counts.source = index
                counts.before = counts.previous
                counts.listed = counts.before
                return true
            }
        }

        private func send(_ change: (inout Counts) -> Bool) {
            let progress = counts.withLock { counts -> IndexProgress? in
                guard change(&counts) else { return nil }
                counts.total = max(counts.total, counts.listed)
                return IndexProgress(total: counts.total, embedded: counts.listed, failed: 0, located: 0)
            }
            if let progress { say(.readingLibrary(progress)) }
        }
    }

    /// What a pass hears as a source is listed: its photos once listed, and each part listed after them.
    private struct Hearing: Sendable {
        var photos: @Sendable (PhotoRead) -> Void = { _ in }
        var step: @Sendable (LibraryStep) -> Void = { _ in }
    }

    /// A listing handed over as it is read: the photos a source reads ahead of it, and what hears each run.
    private struct Chunked: Sendable {
        var start: ListingStart?
        var chunk: @Sendable (ListingChunk) -> Void
    }

    /// Every photo, or nil once the pass is cancelled. With `chunked`, a source that can hands the listing over as it reads it.
    private static func list(
        _ source: any AssetSource, reusing stored: [String: StoredDetails], listed: (@Sendable (Int) -> Void)? = nil, hearing: Hearing = Hearing(),
        chunked: Chunked? = nil,
    ) async -> Result<Listing, SourceError>? {
        await list(source, hearing: hearing) { () async throws(SourceError) in
            // Asked first: a change made while the listing runs is told again next time, never missed.
            let position = await source.changePosition()
            let photos = if let chunked, let chunking = source as? any ChunkedListing {
                try await chunking.assets(reusing: stored, listed: listed ?? { _ in }, startingWith: chunked.start, chunk: chunked.chunk)
            } else if let listed, let counted = source as? any CountedListing {
                try await counted.assets(reusing: stored, listed: listed)
            } else {
                try await source.assets(reusing: stored)
            }
            return .all(photos, position: position)
        }
    }

    /// What changed since `position`; nil when the source cannot say, or once the pass is cancelled.
    private static func list(_ source: any AssetSource, since position: Data, hearing: Hearing) async -> Result<Listing, SourceError>? {
        await list(source, hearing: hearing) { () async throws(SourceError) in try await source.changes(since: position).map(PhotoRead.changes) }
    }

    /// Nil as soon as the pass is cancelled: a source's listing may not look at cancellation, and the pass holds the index's lock.
    private static func list(
        _ source: any AssetSource, hearing: Hearing, photos: @escaping @Sendable () async throws(SourceError) -> PhotoRead?,
    ) async -> Result<Listing, SourceError>? {
        // Left behind by a stop, the listing starts no further read of the source.
        await unlessCancelled { () async -> Result<Listing, SourceError>? in
            do throws(SourceError) {
                guard let photos = try await StepLog.timed("Listing photos", photos), !Task.isCancelled else { return nil }
                hearing.photos(photos)
                hearing.step(.people)
                let people = try await StepLog.timed("Listing people", source.people)
                guard !Task.isCancelled else { return nil }
                hearing.step(.albums)
                let albums = try await StepLog.timed("Listing albums", source.albums)
                guard !Task.isCancelled else { return nil }
                hearing.step(.namedFaces)
                let named = try await StepLog.timed("Listing named faces", source.namedFaces)
                return .success(Listing(photos: photos, people: people, albums: albums, named: named))
            } catch {
                return .failure(error)
            }
        } ?? nil
    }

    /// A whole listing that would drop at least half of a source's indexed photos, and at least this many, is read
    /// again. Below it a short read costs little to put right; above it, a source that answers short once would
    /// empty the index and every vector in it.
    static var massRemoval: Int { 100 }

    /// The listing to save, and whether it was read a second time: a whole listing that would remove most of the
    /// source's photos is saved only when a second read names the same photos, so a source that answers short once
    /// never empties the index.
    private func confirmed(
        _ read: Result<Listing, SourceError>, of source: any AssetSource, reusing stored: [String: StoredDetails],
    ) async throws(IndexingError<Failure>) -> (listing: Result<Listing, SourceError>, readAgain: Bool) {
        guard case .success(let listing) = read, case .all(let photos, _) = listing.photos else { return (read, false) }
        let held = try indexed { () throws(IndexError) in try store.photoIDs(source: source.id) }
        let listed = Set(photos.map(\.id))
        let removed = held.subtracting(listed).count
        guard removed >= Self.massRemoval, removed * 2 >= held.count else { return (read, false) }
        guard let again = await Self.list(source, reusing: stored) else { throw .cancelled }
        guard case .success(let second) = again else { return (again, true) }
        guard case .all(let confirming, _) = second.photos, Set(confirming.map(\.id)) == listed else {
            throw .source(.unreadable("Two listings in a row disagreed while one would remove most of the photos; nothing was removed."))
        }
        return (again, true)
    }

    /// The model loads behind the listing when asked, unless nothing can be waiting for it: no photo is left
    /// to embed and every source says only what changed, so a pass over a complete index loads nothing.
    private func loadsWhileListing(_ options: Options, remaining: Int, sources: [any AssetSource]) throws(IndexingError<Failure>) -> Bool {
        guard options.loadsModelWhileListing else { return false }
        guard remaining == 0 else { return true }
        for source in sources {
            if try indexed({ () throws(IndexError) in try store.changePosition(source: source.id) }) == nil { return true }
        }
        return false
    }

    /// Folders are listed last, and all at once: each may wait on macOS asking the person for access.
    private static func isFolder(_ source: any AssetSource) -> Bool {
        source.id.hasPrefix(AssetSources.folderIDPrefix)
    }

    /// What a pass over stills shares with the first whole listing of its sources, when one of them can hand that
    /// listing over as it reads it: its photos go into the index run by run, and a pass that embeds does so on the
    /// first of them while the rest are listed. Nil otherwise: the library is listed and saved before anything is embedded.
    private func earlyListing(of sources: [any AssetSource], options: Options) throws(IndexingError<Failure>) -> EarlyListing? {
        guard options.job.isStills else { return nil }
        // A scope that filters by albums, events, places, categories, creators or words needs the full listing saved
        // before it can settle against the index.
        if let raw = options.scopeQuery,
           !raw.albums.isEmpty || !raw.events.isEmpty || !raw.places.isEmpty || !raw.placeCandidates.isEmpty
               || !raw.categories.isEmpty || !raw.creators.isEmpty || !raw.words.isEmpty
        {
            return nil
        }
        var early = Set<String>()
        for source in sources where source is any ChunkedListing && !Self.isFolder(source) {
            if try indexed({ () throws(IndexError) in try store.listingReach(source: source.id) }) != .whole { early.insert(source.id) }
        }
        return early.isEmpty ? nil : EarlyListing(sources: early)
    }

    /// Lists every source and makes the index hold what they list: photos, albums, the faces a source names, then
    /// events and places. `say` hears how far it is. With `early`, the photos of its sources go into the index as
    /// their listing reads them.
    private func syncLibrary(
        _ sources: [any AssetSource], options: Options, early: EarlyListing?, say: @escaping @Sendable (IndexStatus) -> Void,
    ) async throws(IndexingError<Failure>) -> Library {
        var library = Library()
        let store = store
        let tally = await ListingTally.counting(sources, say: say, within: options.listingCountLimit)
        func saving(_ step: LibraryStep) -> LibrarySaving {
            LibrarySaving { done, total in say(.savingLibrary(step, done: done, total: total)) }
        }
        /// False when the index refused a source's changes as not adding up: the caller lists everything instead.
        /// `handedOver`, what a listing read as it went already put into the index, counts with what the save does.
        @discardableResult
        func save(_ read: Result<Listing, SourceError>, of source: any AssetSource, handedOver: ListedSummary = ListedSummary()) throws(IndexingError<Failure>) -> Bool {
            let listing: Listing
            switch read {
            case .success(let read): listing = read
            case .failure(.notAnswering):
                library.notAnswering.append(source.id)
                return true
            case .failure(let error): throw .source(error)
            }
            switch listing.photos {
            case .all(let photos, let position):
                var summary = try StepLog.timed("Saving the listing") { () throws(IndexingError<Failure>) in
                    try indexed { () throws(IndexError) in try store.sync(photos, source: source.id, position: position, saved: saving(.photos)) }
                }
                summary.inserted += handedOver.inserted
                summary.updated += handedOver.updated
                library.sync[source.id] = summary
                if source.readsDetails { try indexed { () throws(IndexError) in try store.markDetailsRead(source: source.id) } }
            case .changes(let changes):
                guard let summary = try indexed({ () throws(IndexError) in try store.apply(changes, source: source.id) }) else { return false }
                library.sync[source.id] = summary
            }
            try StepLog.timed("Saving albums") { () throws(IndexingError<Failure>) in
                try indexed { () throws(IndexError) in
                    try store.syncAlbums(
                        listing.albums + (listing.people ?? []), source: source.id, keepingPeople: listing.people == nil, saved: saving(.albums))
                }
            }
            // With the people: a name taken off someone in Photos must not live on in the faces it was on.
            if let named = listing.named { try indexed { () throws(IndexError) in try store.syncNamedFaces(named, source: source.id) } }
            return true
        }
        for (index, source) in sources.filter({ !Self.isFolder($0) }).enumerated() {
            let saved = try indexed { () throws(IndexError) in try store.changePosition(source: source.id) }
            // The listing's count goes out before its saves, so the status never goes back to the listing.
            let hearing = Hearing(
                photos: { read in
                    let count = if case .all(let photos, _) = read, !photos.isEmpty { photos.count } else { Int?.none }
                    tally?.finished(source: index, count: count)
                },
                step: { say(.listingLibrary($0)) })
            // A source that did not answer listed nothing: its count ahead stands for it.
            defer { tally?.finished(source: index, count: nil) }
            if let saved {
                let read = await Self.list(source, since: saved, hearing: hearing)
                if Task.isCancelled { throw .cancelled }
                if let read, try save(read, of: source) { continue }
                tally?.again(source: index)
            }
            let stored = try indexed { () throws(IndexError) in try store.storedDetails(source: source.id) }
            let listed: (@Sendable (Int) -> Void)? = if let tally { { tally.listed($0) } } else { nil }
            guard let early, early.sources.contains(source.id) else {
                guard let listing = await Self.list(source, reusing: stored, listed: listed, hearing: hearing) else { throw .cancelled }
                try save(try await confirmed(listing, of: source, reusing: stored).listing, of: source)
                continue
            }
            // Each run of photos goes into the index as the listing reads it, and the lanes embed them beside it.
            let handedOver = Mutex(ListedSummary())
            let failure = Mutex<IndexError?>(nil)
            let reach = Mutex(Reach())
            let expected = tally?.counted(source: index)
            let chunked = Chunked(start: (options.scopeQuery ?? options.startingWith?()).flatMap(ListingStart.init)) { chunk in
                guard failure.withLock({ $0 == nil }) else { return }
                let open = ListingReach.Open(after: reach.withLock { $0.advanced(by: chunk) }, expected: expected)
                do throws(IndexError) {
                    let settled = try early.settle(chunk.records, source: source.id, reach: open, in: store)
                    handedOver.withLock {
                        $0.inserted += settled.inserted
                        $0.updated += settled.updated
                    }
                } catch {
                    failure.withLock { $0 = $0 ?? error }
                }
            }
            guard let listing = await Self.list(source, reusing: stored, listed: listed, hearing: hearing, chunked: chunked) else { throw .cancelled }
            if let error = failure.withLock({ $0 }) {
                if case .cancelled = error { throw .cancelled }
                throw .index(error)
            }
            let (confirmed, readAgain) = try await confirmed(listing, of: source, reusing: stored)
            // A second read is settled as the runs were, so a photo edited between the two never keeps a vector of its pixels before.
            if readAgain, case .success(let second) = confirmed, case .all(let photos, _) = second.photos {
                let settled = try indexed { () throws(IndexError) in try early.settle(photos, source: source.id, reach: nil, in: store) }
                handedOver.withLock {
                    $0.inserted += settled.inserted
                    $0.updated += settled.updated
                }
            }
            try save(confirmed, of: source, handedOver: handedOver.withLock { $0 })
        }
        let folders = sources.filter(Self.isFolder)
        var stored = [[String: StoredDetails]]()
        for folder in folders { stored.append(try indexed { () throws(IndexError) in try store.storedDetails(source: folder.id) }) }
        let listings = await withTaskGroup(of: (Int, Result<Listing, SourceError>?).self) { group in
            for (index, folder) in folders.enumerated() {
                group.addTask { [stored] in (index, await Self.list(folder, reusing: stored[index])) }
            }
            var listings = [Int: Result<Listing, SourceError>]()
            for await (index, listing) in group { listings[index] = listing ?? nil }
            return listings
        }
        if Task.isCancelled { throw .cancelled }
        for (index, folder) in folders.enumerated() {
            if let listing = listings[index] { try save(try await confirmed(listing, of: folder, reusing: stored[index]).listing, of: folder) }
        }
        try StepLog.timed("Grouping events") { () throws(IndexingError<Failure>) in
            try indexed { () throws(IndexError) in try store.rebuildEvents(grouped: saving(.events)) }
        }
        if places.isInstalled { _ = try StepLog.timed("Naming places") { () throws(IndexingError<Failure>) in try assignPlaces(saving(.places)) } }
        return library
    }

    /// The encoders `preloaded` loads, once they are; `waiting` hears every second the pass still waits.
    /// A cold load runs for half a minute and never looks at cancellation: a stop leaves it behind.
    private func encoders(
        _ preloaded: Task<Result<[any ImageEncoding<Failure>], Failure>?, Never>, waiting: @escaping @Sendable () -> Void,
    ) async throws(IndexingError<Failure>) -> [any ImageEncoding<Failure>] {
        // Told again every second while the pass waits, so a watcher sees the wait go on through a cold load.
        let ticking = Task {
            while (try? await Task.sleep(for: .seconds(1))) != nil { waiting() }
        }
        let loaded = await withTaskCancellationHandler { await preloaded.value } onCancel: { preloaded.cancel() }
        ticking.cancel()
        switch loaded {
        case nil: throw .cancelled
        case .success(let made)?:
            if Task.isCancelled { throw .cancelled }
            return made
        case .failure(let error)?: throw .failed(error)
        }
    }

    public func update(sources: [any AssetSource], options: Options = Options()) async throws(IndexingError<Failure>) -> IndexSummary {
        let start = ContinuousClock.now
        let remaining = try indexed { () throws(IndexError) in try store.remaining() }
        if let pause = options.pause, let reason = pause(remaining) {
            return try paused(reason, since: start)
        }
        state.send(.readingLibrary(nil))
        StepLog.pass()
        let encoderCount = options.encoders
        let embedding = embedding
        let gate = StatusGate(state)
        let load = { @Sendable in Task { await Self.unlessCancelled { await Self.loadEncoders(embedding, count: encoderCount) } } }
        if let early = try earlyListing(of: sources, options: options) {
            guard options.embeds else {
                // Closed however the listing ends, so a run it reads after a stop is not written.
                defer { early.close() }
                return try listed(try await syncLibrary(sources, options: options, early: early, say: gate.library), since: start)
            }
            // Loaded at once when photos wait or the caller asked; else with the listing's first photos, so an empty library loads nothing.
            let preloaded = remaining > 0 || options.loadsModelWhileListing ? load() : nil
            defer { preloaded?.cancel() }
            return try await update(sources: sources, options: options, whileListing: early, preloaded: preloaded, load: load, gate: gate, since: start)
        }
        // A load a stop leaves behind holds only the backend, so the index closes with the pass.
        let preloaded = try loadsWhileListing(options, remaining: remaining, sources: sources) ? load() : nil
        defer { preloaded?.cancel() }
        let library = options.job.isStills ? try await syncLibrary(sources, options: options, early: nil, say: gate.library) : Library()
        if options.retryFailures { try indexed { () throws(IndexError) in try store.clearFailures() } }
        // A source that did not answer would hold every load of its photos the same way: they stay pending.
        let byID = Dictionary(sources.filter { !library.notAnswering.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Only photos of the sources this pass runs over: no lane here can load another source's photos.
        let sourceIDs = Set(byID.keys)

        // The job that asked for the listing says when it is done.
        guard options.embeds else { return try listed(library, since: start) }
        let settledScope: PhotoQuery? = if let resolve = options.scope {
            try indexed { () throws(IndexError) in try resolve() }
        } else {
            nil
        }
        // A pass with nothing to embed must not load the model to find that out: the watching service
        // runs one for every change in the library, and the Neural Engine takes 25 s to load.
        let hasWork: Bool = switch options.job {
        // The count first: finding that nothing is pending with the paged query scans and sorts every photo.
        case .stills: try indexed { () throws(IndexError) in
            guard try store.remaining() > 0 else { return false }
            if let settledScope {
                return try self.hasPendingEmbeddings(matching: settledScope, from: sourceIDs)
            }
            return try !store.pendingEmbeddings(from: sourceIDs, after: nil, limit: 1).isEmpty
        }
        case .videoFrames(let query): try !indexed { () throws(IndexError) in try store.pendingFrames(query, from: sourceIDs, after: nil, limit: 1) }.isEmpty
        }
        guard hasWork else {
            let progress = try indexed { () throws(IndexError) in try store.progress() }
            state.send(.ready(progress))
            return IndexSummary(
                sync: library.sync, embedded: 0, failed: 0, unavailable: 0, fromLocal: 0, fromRemote: 0, encoders: 0,
                duration: ContinuousClock.now - start, embeddingDuration: .zero, progress: progress, notAnswering: library.notAnswering,
            )
        }

        if let pause = options.pause, let reason = pause(try indexed { () throws(IndexError) in try store.remaining() }) {
            return try paused(reason, since: start, sync: library.sync, notAnswering: library.notAnswering)
        }
        state.send(.loadingModel)
        let state = state
        let encoders = try await encoders(preloaded ?? load()) { state.send(.loadingModel) }
        let embedded = try await embed(byID, from: { sourceIDs }, options: options, scope: settledScope, encoders: encoders, early: nil, gate: gate)
        return try finished(library, embedded, since: start)
    }

    /// Whether any still matching `scope` (including its exact region filters) waits for a vector.
    private func hasPendingEmbeddings(matching scope: PhotoQuery, from sourceIDs: Set<String>?) throws(IndexError) -> Bool {
        var cursor: PendingCursor?
        while true {
            let rows = try store.pendingEmbeddings(matching: scope, from: sourceIDs, after: cursor, limit: scope.hasRegion ? Self.shortPage : 1)
            if rows.contains(where: { scope.containsRegion($0.record) }) { return true }
            guard let last = rows.last else { return false }
            cursor = last.cursor
        }
    }

    /// The summary of a pass that lists and stops there.
    private func listed(_ library: Library, since start: ContinuousClock.Instant) throws(IndexingError<Failure>) -> IndexSummary {
        IndexSummary(
            sync: library.sync, embedded: 0, failed: 0, unavailable: 0, fromLocal: 0, fromRemote: 0, encoders: 0,
            duration: ContinuousClock.now - start, embeddingDuration: .zero,
            progress: try indexed { () throws(IndexError) in try store.progress() }, notAnswering: library.notAnswering,
        )
    }

    /// A pass over a library whose first listing is handed over as it is read: the listing and its saves on one side,
    /// the lanes and encoders on the other, the lanes starting on the first run of photos. The pass ends when both have.
    private func update(
        sources: [any AssetSource], options: Options, whileListing early: EarlyListing,
        preloaded: Task<Result<[any ImageEncoding<Failure>], Failure>?, Never>?,
        load: @escaping @Sendable () -> Task<Result<[any ImageEncoding<Failure>], Failure>?, Never>, gate: StatusGate,
        since start: ContinuousClock.Instant,
    ) async throws(IndexingError<Failure>) -> IndexSummary {
        if options.retryFailures { try indexed { () throws(IndexError) in try store.clearFailures() } }
        let settledScope: PhotoQuery? = if let resolve = options.scope {
            try indexed { () throws(IndexError) in try resolve() }
        } else {
            nil
        }
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let library = Mutex(Library())
        let embedded = Mutex(Embedded())
        let store = store
        // Until the listing ends, only what it hands over; then every source that answered.
        let feedable = { @Sendable () -> Set<String> in
            early.isClosed ? Set(byID.keys).subtracting(library.withLock(\.notAnswering)) : early.sources
        }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    // Closed however the listing ends, so the lanes never wait for photos that will not come.
                    defer { early.close() }
                    let synced = try await self.syncLibrary(sources, options: options, early: early, say: gate.library)
                    library.withLock { $0 = synced }
                }
                group.addTask {
                    do {
                        // Nothing is loaded, counted or said before the listing has handed over a photo to embed; a
                        // listing that ends without one leaves nothing to do.
                        var seen = 0
                        while true {
                            let arrival = await early.arrival(after: seen)
                            try Task.checkCancellation()
                            let ready = if let settledScope {
                                try self.hasPendingEmbeddings(matching: settledScope, from: nil)
                            } else {
                                try preloaded != nil || !store.pendingEmbeddings(from: nil, after: nil, limit: 1).isEmpty
                            }
                            if ready { break }
                            guard let arrival else { return }
                            seen = arrival
                        }
                        // The model's wait shows only once the library has nothing more to say.
                        let encoders = try await self.encoders(preloaded ?? load()) { if early.isClosed { gate.library(.loadingModel) } }
                        let done = try await self.embed(byID, from: feedable, options: options, scope: settledScope, encoders: encoders, early: early, gate: gate)
                        embedded.withLock { $0 = done }
                    } catch {
                        // A model that cannot load must not take the listing with it: the library is saved first, as it
                        // was when the listing came before the model. A stop goes straight through.
                        if !Task.isCancelled { await early.ended() }
                        throw error
                    }
                }
                // The first error leaves and cancels the other side.
                while try await group.next() != nil { }
            }
        } catch {
            throw Self.failure(error)
        }
        if Task.isCancelled { throw .cancelled }
        return try finished(library.withLock { $0 }, embedded.withLock { $0 }, since: start)
    }

    /// What a pass's task group threw, as the pass's error.
    private static func failure(_ error: any Error) -> IndexingError<Failure> {
        // Whatever a cancelled encoder or request threw on its way out, the pass was cancelled.
        if Task.isCancelled { return .cancelled }
        switch error {
        case let error as IndexingError<Failure>: return error
        case let error as IndexError: return .index(error)
        case let error as Failure: return .failed(error)
        case is CancellationError: return .cancelled
        default: return .index(.io(error.localizedDescription))
        }
    }

    /// The pass's last status and its summary.
    private func finished(_ library: Library, _ embedded: Embedded, since start: ContinuousClock.Instant) throws(IndexingError<Failure>) -> IndexSummary {
        let progress = try indexed { () throws(IndexError) in try store.progress() }
        state.send(embedded.paused.map { .paused($0, progress) } ?? .ready(progress))
        let final = embedded.counters
        return IndexSummary(
            sync: library.sync, embedded: final.embedded, failed: final.failed, unavailable: final.unavailable,
            fromLocal: final.fromLocal, fromRemote: final.fromRemote, encoders: embedded.encoders,
            duration: ContinuousClock.now - start, embeddingDuration: embedded.duration, progress: progress,
            notAnswering: library.notAnswering, paused: embedded.paused, timedOut: final.timedOut,
        )
    }

    /// How long the lanes may bring no photo, beside a listing, before a batch held short is embedded as it is.
    private static var idleTick: Duration { .milliseconds(100) }

    /// The photos a page hands to the lanes while a pass may be asked where to start, or embeds beside its listing:
    /// short, so the pass turns to the photos asked for, or just listed, within a couple of seconds.
    private static var shortPage: Int { 256 }

    /// Loads and embeds the pending photos of `sources()`, asked before every page: the photos `options.startingWith`
    /// names first, then the rest, each newest first. With `early`, beside a listing that is still handing photos
    /// to the index: the lanes wait for it when they have caught up, and look once more from the top when it ends.
    private func embed(
        _ byID: [String: any AssetSource], from sources: @escaping @Sendable () -> Set<String>, options: Options, scope: PhotoQuery?,
        encoders: [any ImageEncoding<Failure>], early: EarlyListing?, gate: StatusGate,
    ) async throws(IndexingError<Failure>) -> Embedded {
        if Task.isCancelled { throw .cancelled }
        let base = try indexed { () throws(IndexError) in try store.progress() }
        let counters = Mutex(Counters())
        let pausedFor = Mutex<IndexPause?>(nil)
        /// The pause once one was seen, which every lane then keeps to; the photos left come from this pass's own counts.
        @Sendable func pausing() -> Bool {
            if pausedFor.withLock({ $0 }) != nil { return true }
            guard let pause = options.pause else { return false }
            let done = counters.withLock { $0.embedded + $0.failed + $0.unloadable }
            // A listing still open has more to hand over than a source that cannot count ahead let the index know.
            let left = max(early.map { $0.isClosed ? 0 : 1 } ?? 0, base.remaining - done)
            guard let reason = pause(left) else { return false }
            pausedFor.withLock { $0 = $0 ?? reason }
            return true
        }
        let embedStart = ContinuousClock.now
        // A library whose first listing named no photo has nothing to say here.
        if early == nil || base.total > 0 { gate.embedding(.embedding(base, photosPerSecond: 0)) }
        defer { for source in byID.values { (source as? any BatchAssetLookup)?.clearPrefetchedAssets() } }

        let records = AsyncChannel<(rowID: Int64, record: PhotoRecord)>()
        // Unbounded: a local miss must never wait for a busy remote lane. Records are a few hundred bytes.
        let remoteQueue = WorkQueue<(rowID: Int64, record: PhotoRecord)>()
        // Nil is a tick, sent while the lanes may be waiting for a listing: it lets a batch held short go out.
        let units = AsyncChannel<Unit?>()
        let batches = AsyncChannel<[Unit]>()
        let job = options.job
        let scheduled = early?.scheduled ?? Scheduled()

        @Sendable func load(_ item: (rowID: Int64, record: PhotoRecord), _ source: (any AssetSource)?, _ lane: FetchLane) async throws(LoadTimedOut) -> Unit? {
            switch job {
            case .stills:
                guard let image = try await source?.indexingImage(for: item.record, side: side, lane: lane) else { return nil }
                return Unit(rowID: item.rowID, signature: item.record.contentSignature, frames: [(nil, image)])
            case .videoFrames:
                let frames = try await source?.videoFrames(for: item.record, side: side, lane: lane) ?? []
                return frames.isEmpty ? nil : Unit(rowID: item.rowID, signature: item.record.contentSignature, frames: frames.map { ($0.time.seconds, $0.image) })
            }
        }
        let side = embedding.imageSide
        let batchSize = encoders[0].batchSize
        let store = store

        // A photo no lane can load (Photos lists some videos at 0x0, a folder holds a corrupt file) is
        // stored as a failure, so the index can finish; `--retry-failures` tries again. A cancelled
        // load and one that ran out of time are not: the photo stays pending.
        @Sendable func recordUnavailable(_ item: (rowID: Int64, record: PhotoRecord)) throws(IndexError) {
            guard !Task.isCancelled else { return }
            switch job {
            case .stills:
                // Pixels the listing has since found changed may load: the photo is handed over again.
                if let early {
                    // Counted with the write, as a batch is.
                    _ = try early.unlessRepixeled(item.rowID, signature: item.record.contentSignature) { () throws(IndexError) in
                        try store.markUnavailable(item.rowID)
                        counters.withLock {
                            $0.unavailable += 1
                            $0.unloadable += 1
                        }
                    }
                    return
                }
                try store.markUnavailable(item.rowID)
            case .videoFrames: try store.markFramesUnreadable(item.rowID)
            }
            counters.withLock {
                $0.unavailable += 1
                $0.unloadable += 1
            }
        }

        let afterListing = ProgressAfterListing()
        @Sendable func report() {
            let current = counters.withLock { $0 }
            var progress = base
            progress.embedded += current.embedded
            progress.failed += current.failed
            if let early {
                if !early.isClosed {
                    // While the listing runs it also updates and removes what the index held: only the index has the counts.
                    if let now = try? store.progress() { progress = now }
                } else if let now = afterListing.progress(embedded: current.embedded, failed: current.failed + current.unloadable, {
                    early.betweenSaves { () -> ProgressAfterListing.Counted? in
                        guard let now = try? store.progress() else { return nil }
                        let counted = counters.withLock { $0 }
                        return ProgressAfterListing.Counted(progress: now, embedded: counted.embedded, failed: counted.failed + counted.unloadable)
                    }
                }) {
                    progress = now
                }
            }
            let seconds = (ContinuousClock.now - embedStart).seconds
            gate.embedding(.embedding(progress, photosPerSecond: seconds > 0 ? Double(current.embedded) / seconds : 0))
        }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Producers: feeder, local lane, remote lane. The image channel closes when all are done.
                group.addTask {
                    defer { units.finish() }
                    try await withThrowingTaskGroup(of: Void.self) { lanes in
                        lanes.addTask {
                            defer { records.finish() }
                            typealias Page = [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]
                            // Two places in the newest-first order: among the photos to start with, and among all of them.
                            var first: PendingCursor?, rest: PendingCursor?
                            var start: PhotoQuery?
                            /// The arrival at which the photos to start with ran out: no more of them until the listing hands over more.
                            var firstEnded: Int?
                            var seen = 0
                            var lookedAgain = early == nil
                            feed: while !Task.isCancelled {
                                let room = options.limit.map { $0 - counters.withLock(\.scheduled) } ?? Self.page
                                guard room > 0 else { break }
                                let asked = scope == nil && job.isStills ? options.startingWith?() : nil
                                if asked != start { (start, first, firstEnded) = (asked, nil, nil) }
                                let limit = min(early != nil || options.startingWith != nil ? Self.shortPage : Self.page, room)
                                let sourceIDs = sources()
                                // Read before the page: photos that arrive while it is read are looked for next time.
                                let arrival = early?.generation ?? 0
                                var page: Page?
                                if let start, firstEnded != arrival {
                                    let rows = try store.pendingEmbeddings(matching: start, from: sourceIDs, after: first, limit: limit)
                                    if let last = rows.last {
                                        (first, firstEnded) = (last.cursor, nil)
                                        page = rows.filter { start.containsRegion($0.record) }
                                    } else {
                                        firstEnded = arrival
                                    }
                                }
                                if page == nil {
                                    let rows: Page = switch job {
                                    case .stills:
                                        if let scope {
                                            try store.pendingEmbeddings(matching: scope, from: sourceIDs, after: rest, limit: limit)
                                        } else {
                                            try store.pendingEmbeddings(from: sourceIDs, after: rest, limit: limit)
                                        }
                                    case .videoFrames(let query): try store.pendingFrames(query, from: sourceIDs, after: rest, limit: limit)
                                    }
                                    if let last = rows.last {
                                        rest = last.cursor
                                        page = switch job {
                                        case .stills:
                                            if let scope { rows.filter { scope.containsRegion($0.record) } } else { rows }
                                        case .videoFrames(let query): rows.filter { query.containsRegion($0.record) }
                                        }
                                    }
                                }
                                guard let page else {
                                    // Nothing is pending at either place. Beside a listing, more may come.
                                    guard let early, !lookedAgain else { break }
                                    // From the top either way: the places may stand among older photos the index
                                    // already held, below everything the listing hands over next.
                                    if let next = await early.arrival(after: seen) {
                                        seen = next
                                    } else {
                                        // The listing has ended: once more, for what was saved out of order.
                                        lookedAgain = true
                                    }
                                    (first, rest, firstEnded) = (nil, nil, nil)
                                    continue
                                }
                                let wanted = scheduled.rows.withLock { rows in page.filter { rows.insert($0.rowID).inserted } }
                                var idsBySource = [String: [String]]()
                                for item in wanted { idsBySource[item.record.source, default: []].append(item.record.id) }
                                for (sourceID, ids) in idsBySource {
                                    if let batch = byID[sourceID] as? any BatchAssetLookup {
                                        await batch.prefetchAssets(ids: ids, for: .indexing)
                                    }
                                }
                                counters.withLock { $0.scheduled += wanted.count }
                                for item in wanted {
                                    // A pause stops scheduling; what is loading or embedding finishes and is saved.
                                    if pausing() { break feed }
                                    await records.send((item.rowID, item.record))
                                }
                            }
                        }
                        lanes.addTask {
                            defer { remoteQueue.finish() }
                            try await withThrowingTaskGroup(of: Void.self) { workers in
                                for _ in 0..<options.localWorkers {
                                    workers.addTask {
                                        for await item in records {
                                            let source = byID[item.record.source]
                                            let unit: Unit?, timedOut: Bool
                                            do throws(LoadTimedOut) {
                                                (unit, timedOut) = (try await load(item, source, .local), false)
                                            } catch {
                                                (unit, timedOut) = (nil, true)
                                            }
                                            options.heard?()
                                            if let unit {
                                                counters.withLock { $0.fromLocal += 1 }
                                                await units.send(unit)
                                            } else if source?.hasRemoteLane == true, options.remoteWorkers > 0 {
                                                remoteQueue.push(item)
                                            } else if timedOut || source?.hasRemoteStore == true {
                                                // Out of time, or only in iCloud and this pass does not fetch from it: still pending.
                                                counters.withLock {
                                                    $0.unavailable += 1
                                                    if timedOut { $0.timedOut += 1 }
                                                }
                                            } else {
                                                try recordUnavailable(item)
                                            }
                                        }
                                    }
                                }
                                // A failed write stops the pass: the first error leaves and cancels the workers.
                                while try await workers.next() != nil { }
                            }
                        }
                        lanes.addTask {
                            try await withThrowingTaskGroup(of: Void.self) { workers in
                                for _ in 0..<options.remoteWorkers {
                                    workers.addTask {
                                        // A paused pass claims nothing more from the queue: those photos stay pending.
                                        while !pausing(), let item = await remoteQueue.next() {
                                            let unit: Unit?
                                            do throws(LoadTimedOut) {
                                                unit = try await load(item, byID[item.record.source], .remote)
                                                options.heard?()
                                            } catch {
                                                options.heard?()
                                                // Out of time is not unloadable: the photo stays pending for the next pass.
                                                counters.withLock {
                                                    $0.unavailable += 1
                                                    $0.timedOut += 1
                                                }
                                                continue
                                            }
                                            if let unit {
                                                counters.withLock { $0.fromRemote += 1 }
                                                await units.send(unit)
                                            } else {
                                                try recordUnavailable(item)
                                            }
                                        }
                                    }
                                }
                                while try await workers.next() != nil { }
                            }
                        }
                        if let early {
                            lanes.addTask {
                                while !early.isClosed, (try? await Task.sleep(for: Self.idleTick)) != nil { await units.send(nil) }
                            }
                        }
                        // The first error cancels the other lanes instead of waiting for them.
                        while try await lanes.next() != nil { }
                    }
                }
                // Collector: whole units in arrival order, up to one model batch of images; a full batch goes out at
                // once, and a short one when the lanes are done, or when a whole tick passed without a photo: they wait
                // for the listing then. A unit is never split, so a video commits at once.
                group.addTask {
                    var batch = [Unit]()
                    var count = 0
                    var quiet = false
                    for await unit in units {
                        guard let unit else {
                            if quiet, !batch.isEmpty {
                                await batches.send(batch)
                                batch.removeAll(keepingCapacity: true)
                                count = 0
                            }
                            quiet = true
                            continue
                        }
                        quiet = false
                        if count + unit.frames.count > batchSize, !batch.isEmpty {
                            await batches.send(batch)
                            batch.removeAll(keepingCapacity: true)
                            count = 0
                        }
                        batch.append(unit)
                        count += unit.frames.count
                        if count >= batchSize {
                            await batches.send(batch)
                            batch.removeAll(keepingCapacity: true)
                            count = 0
                        }
                    }
                    if !batch.isEmpty { await batches.send(batch) }
                    batches.finish()
                }
                // Encoders: each takes the next ready batch, embeds it and commits it.
                for encoder in encoders {
                    group.addTask {
                        var lastReport = ContinuousClock.now
                        for await batch in batches {
                            // A vector with a value that is not a number would score as one in every search: it failed.
                            let vectors = try await encoder.embed(batch.flatMap { $0.frames.map(\.image) })
                                .map { vector in vector.flatMap { $0.allSatisfy(\.isFinite) ? $0 : nil } }
                            var saved = [(rowID: Int64, vector: [Float], signature: String)](), failures = [(rowID: Int64, reason: String, signature: String)]()
                            var frames = [(rowID: Int64, frames: [(time: Double, vector: [Float])])](), frameless = [Int64]()
                            var offset = 0
                            for unit in batch {
                                let unitVectors = vectors[offset..<offset + unit.frames.count]
                                offset += unit.frames.count
                                switch job {
                                case .stills:
                                    if let vector = unitVectors.first ?? nil { saved.append((unit.rowID, vector, unit.signature)) }
                                    else { failures.append((unit.rowID, "embedding failed", unit.signature)) }
                                case .videoFrames:
                                    let read = zip(unit.frames, unitVectors).compactMap { frame, vector in vector.map { (frame.time ?? 0, $0) } }
                                    // A video no frame of which has a vector would be indexed with nothing to find it by.
                                    if read.isEmpty { frameless.append(unit.rowID) } else { frames.append((unit.rowID, read)) }
                                }
                            }
                            // An encoder that finishes after the pass was stopped writes nothing.
                            try Task.checkCancellation()
                            switch job {
                            case .stills:
                                if let early {
                                    // Counted under the lock of the save, so a count of the index never falls between the two.
                                    try early.save(saved, failures: failures, in: store) { vectors, failed in
                                        counters.withLock {
                                            $0.embedded += vectors
                                            $0.failed += failed
                                        }
                                    }
                                } else {
                                    try store.saveEmbeddings(saved.map { ($0.rowID, $0.vector) }, failures: failures.map { ($0.rowID, $0.reason) })
                                    counters.withLock {
                                        $0.embedded += saved.count
                                        $0.failed += failures.count
                                    }
                                }
                            case .videoFrames:
                                try store.saveFrames(frames)
                                for rowID in frameless { try store.markFramesUnreadable(rowID) }
                                counters.withLock {
                                    $0.embedded += frames.count
                                    $0.failed += frameless.count
                                }
                            }
                            options.heard?()
                            if ContinuousClock.now - lastReport > .milliseconds(250) {
                                lastReport = .now
                                report()
                            }
                        }
                    }
                }
                // Not waitForAll: it waits out siblings, so a failed encoder would leave the others
                // blocked on send forever. The first error leaves the body and cancels the group.
                while try await group.next() != nil { }
            }
        } catch {
            throw Self.failure(error)
        }
        if Task.isCancelled { throw .cancelled }
        return Embedded(
            counters: counters.withLock { $0 }, encoders: encoders.count, duration: ContinuousClock.now - embedStart,
            paused: pausedFor.withLock { $0 })
    }

    /// A pass the power setting stopped before it embedded anything.
    private func paused(
        _ reason: IndexPause, since start: ContinuousClock.Instant, sync: [String: SyncSummary] = [:], notAnswering: [String] = [],
    ) throws(IndexingError<Failure>) -> IndexSummary {
        let progress = try indexed { () throws(IndexError) in try store.progress() }
        state.send(.paused(reason, progress))
        return IndexSummary(
            sync: sync, embedded: 0, failed: 0, unavailable: 0, fromLocal: 0, fromRemote: 0, encoders: 0,
            duration: ContinuousClock.now - start, embeddingDuration: .zero, progress: progress, notAnswering: notAnswering, paused: reason,
        )
    }
}

/// A pass's progress once the listing beside it has ended: counted in the index once, then that count with what the
/// pass has embedded since. Counting for every report cost a pass about a twentieth of its time on a 50,000-photo library.
final class ProgressAfterListing: Sendable {
    /// The index's progress, with what the pass had embedded and failed at that moment.
    struct Counted: Sendable {
        var progress: IndexProgress
        var embedded: Int
        var failed: Int
    }

    private let counted = Mutex<Counted?>(nil)

    /// The progress of a pass that has embedded `embedded` photos and failed `failed` so far; nil until `read`, asked
    /// at each call until it answers once, has given the index's count.
    func progress(embedded: Int, failed: Int, _ read: () -> Counted?) -> IndexProgress? {
        counted.withLock { state in
            if state == nil { state = read() }
            guard let first = state else { return nil }
            var progress = first.progress
            progress.embedded += max(0, embedded - first.embedded)
            progress.failed += max(0, failed - first.failed)
            return progress
        }
    }
}

extension ListingStart {
    /// What of `query` a source can find without reading every photo; nil when that narrows nothing.
    init?(_ query: PhotoQuery) {
        self.init(
            from: query.from, to: query.to, favoritesOnly: query.favoritesOnly, kinds: query.kinds, excludesScreenshots: query.excludeScreenshots)
        if isEmpty { return nil }
    }
}

extension Indexer {
    /// The job's query for one source, or nil when `PhotoQuery.sources` leaves that source out. The SQL
    /// filters only test a region's bounding box, so each page is checked with `containsRegion` too.
    public static func scope(_ query: PhotoQuery, to source: any AssetSource) -> PhotoQuery? {
        guard query.sources.isEmpty || query.sources.contains(source.id) else { return nil }
        var scoped = query
        scoped.sources = [source.id]
        return scoped
    }

    public typealias CreatorSummary = PoolIndex.CreatorSummary

    /// Reads which app made each photo in `query` from its original. Separate from indexing: an
    /// original not on this Mac downloads from iCloud (about a second each) unless `network` is false.
    public func readCreators(source: any AssetSource, query: PhotoQuery, network: Bool) async throws(IndexingError<Failure>) -> CreatorSummary {
        let start = ContinuousClock.now
        let depth = network ? 2 : 1
        var checked = 0, found = 0
        guard let scoped = Self.scope(query, to: source) else { return CreatorSummary(checked: 0, found: 0, unreadable: 0, duration: .zero) }
        defer { (source as? any BatchAssetLookup)?.clearPrefetchedAssets() }
        let unreadable = try await runJob(
            width: network ? 32 : 16, batch: 32,
            preparePage: { ids in await (source as? any BatchAssetLookup)?.prefetchAssets(ids: ids, for: .job) },
            page: { (cursor: Int64?) throws(IndexError) in
                let rows = try store.pendingCreators(scoped, depth: depth, after: cursor ?? 0, limit: 256)
                return (rows.filter { scoped.containsRegion($0.record) }.map { ($0.rowID, $0.record.id) }, rows.last?.rowID)
            },
            work: { (id: String) -> Result<String?, Failure>? in
                switch await source.creator(for: id, network: network) {
                case .app(let bundleID): .success(bundleID)
                case .none: .success(nil)
                case .unreadable: nil
                }
            },
            save: { answers throws(IndexError) in
                try store.saveCreators(answers.map { ($0.rowID, $0.output) }, depth: depth)
                checked += answers.count
                found += answers.count { $0.output != nil }
                state.send(.readingCreators(checked: checked, found: found))
            },
        )
        return CreatorSummary(checked: checked, found: found, unreadable: unreadable, duration: ContinuousClock.now - start)
    }

    /// The loop every opt-in job runs: pages of pending photos in the store's order, `width` at once, saved
    /// every `batch` answers so a stop loses little. `page` gives the photos to work on and the last
    /// row it looked at, so a page with nothing inside the job's region does not end the job. `work`
    /// answers nil for a photo it could not read this time (it stays pending) and a failure to stop
    /// the job. Answers already in hand are saved before a failure or a Ctrl-C leaves: they are
    /// finished work, some of it paid for.
    /// `runJob` over pages by row id, from the first row.
    public func runJob<Item: Sendable, Output: Sendable>(
        width: Int, batch: Int,
        page: (_ after: Int64) throws(IndexError) -> (items: [(rowID: Int64, item: Item)], last: Int64?),
        work: @escaping @Sendable (Item) async -> Result<Output, Failure>?,
        save: ([(rowID: Int64, output: Output)]) throws(IndexError) -> Void,
    ) async throws(IndexingError<Failure>) -> Int {
        try await runJob(width: width, batch: batch, page: { (cursor: Int64?) throws(IndexError) in try page(cursor ?? 0) }, work: work, save: save)
    }

    public func runJob<Item: Sendable, Output: Sendable, Cursor>(
        width: Int, batch: Int,
        shouldStop: (() -> Bool)? = nil,
        page: (_ after: Cursor?) throws(IndexError) -> (items: [(rowID: Int64, item: Item)], last: Cursor?),
        work: @escaping @Sendable (Item) async -> Result<Output, Failure>?,
        save: ([(rowID: Int64, output: Output)]) throws(IndexError) -> Void,
    ) async throws(IndexingError<Failure>) -> Int {
        try await runJob(width: width, batch: batch, preparePage: nil, shouldStop: shouldStop, page: page, work: work, save: save)
    }

    func runJob<Item: Sendable, Output: Sendable, Cursor>(
        width: Int, batch: Int,
        preparePage: ((_ items: [Item]) async -> Void)?,
        shouldStop: (() -> Bool)? = nil,
        page: (_ after: Cursor?) throws(IndexError) -> (items: [(rowID: Int64, item: Item)], last: Cursor?),
        work: @escaping @Sendable (Item) async -> Result<Output, Failure>?,
        save: ([(rowID: Int64, output: Output)]) throws(IndexError) -> Void,
    ) async throws(IndexingError<Failure>) -> Int {
        // Less than one at once would read nothing, and a range that ends below zero ends the process.
        let width = max(1, width)
        var unreadable = 0
        var cursor: Cursor?
        while !Task.isCancelled {
            if shouldStop?() == true { break }
            let next = try indexed { () throws(IndexError) in try page(cursor) }
            let (items, last) = (next.items, next.last)
            guard let last else { break }
            cursor = last
            if let preparePage, !items.isEmpty { await preparePage(items.map(\.item)) }
            var failure: IndexingError<Failure>?
            var stopped = false
            await withTaskGroup(of: (rowID: Int64, answer: Result<Output, Failure>?).self) { group in
                var pending = items.makeIterator()
                func addNext() {
                    guard failure == nil, !stopped, !Task.isCancelled, let next = pending.next() else { return }
                    if shouldStop?() == true {
                        stopped = true
                        return
                    }
                    group.addTask { (next.rowID, await work(next.item)) }
                }
                for _ in 0..<width { addNext() }
                var answers = [(rowID: Int64, output: Output)]()
                func flush() {
                    guard !answers.isEmpty else { return }
                    do throws(IndexError) {
                        try save(answers)
                    } catch {
                        failure = failure ?? .index(error)
                        group.cancelAll()
                    }
                    answers.removeAll()
                }
                for await result in group {
                    switch result.answer {
                    case nil: unreadable += 1
                    case .success(let output)?: answers.append((result.rowID, output))
                    case .failure(let error)?:
                        failure = failure ?? .failed(error)
                        group.cancelAll()
                    }
                    addNext()
                    if answers.count >= batch { flush() }
                }
                flush()
            }
            if Task.isCancelled { throw .cancelled }
            if let failure { throw failure }
            if stopped { break }
        }
        if Task.isCancelled { throw .cancelled }
        return unreadable
    }
}

extension Indexer {
    /// Gives every located photo without one its place, and says how many it looked up; the names
    /// load only when there is work. Run by every sync once places are installed, and by
    /// a host after it installs places, for the photos indexed before.
    @discardableResult
    public func assignPlaces() throws(IndexingError<Failure>) -> Int {
        try assignPlaces(.ignored)
    }

    /// Reports each photo looked up, and the save as the last row.
    func assignPlaces(_ saved: LibrarySaving) throws(IndexingError<Failure>) -> Int {
        let photos = try indexed { () throws(IndexError) in try store.unplacedPhotos() }
        guard !photos.isEmpty else { return 0 }
        let rows = photos.count + 1
        saved.row(0, of: rows)
        let lookup: any PlaceLookup
        do throws(Failure) { lookup = try places.lookup() } catch { throw .failed(error) }
        var placed = [(Int64, Places.Place?)]()
        placed.reserveCapacity(photos.count)
        for photo in photos {
            placed.append((photo.rowID, lookup.place(for: photo.location)))
            saved.row(placed.count, of: rows)
        }
        try indexed { () throws(IndexError) in try store.savePlaces(placed) }
        saved.row(rows, of: rows)
        return photos.count
    }
}

extension Indexer {
    public typealias TextSummary = PoolIndex.TextSummary

    /// How many photos the text reader reads at once. A reader such as Vision works on the caller's thread and waits on
    /// its own locks there, so with every thread of the shared pool reading, nothing else on the pool (downloads handing
    /// over, timeouts, saving, the app's searches) got a turn and reading slowed until it stopped.
    /// - A Mac (`availableMemory` nil) keeps four threads free: 8 at once read 36 photos a second where 32 read 50.
    /// - A phone keeps two free and reads with the rest while its memory allows a read per 200 MB: on an iPhone 17 Pro
    ///   Max, Vision read 19 photos a second 2 at once and 31 at 6, where cores less four left it 2.
    static func textReaders(cores: Int, availableMemory: UInt64?) -> Int {
        guard let availableMemory else { return max(2, cores - 4) }
        return min(max(2, cores - 2), max(2, Int(availableMemory / (200 << 20))))
    }

    /// What the system lets this process still allocate, where it says (iOS and visionOS); nil on a Mac.
    static var availableMemory: UInt64? {
        #if os(iOS) || os(visionOS)
        UInt64(os_proc_available_memory())
        #else
        nil
        #endif
    }

    /// Reads the text in each still matching `query`, through the indexing lanes: the copy on this
    /// Mac when there is one, else iCloud unless the source fetches nothing remote. `width` photos are
    /// in flight at once, each held at reading size.
    /// Without `network`, only images on the device are read; the rest stay unread for a later job.
    public func readText(source: any AssetSource, query: PhotoQuery, width: Int = 32, network: Bool = true) async throws(IndexingError<Failure>) -> TextSummary {
        try await readText(source: source, query: query, width: width, network: network, pause: nil).summary
    }

    /// `readText(source:query:width:network:)`, asking `pause` before each photo starts with the photos left in its page;
    /// a reason ends the job after the photos in flight and comes back with what it read. With `oldest`, only stills at that
    /// place in the newest-first order or newer are read (`oldest(ofNewest:in:_:)`). With the network, the stills are read a
    /// run of `jobRun` unread ones at a time, newest run first (`runs(of:through:downloading:pending:_:)`).
    package func readText(
        source: any AssetSource, query: PhotoQuery, width: Int, network: Bool, pause: (@Sendable (_ remaining: Int) -> IndexPause?)?,
        likely: Likely? = nil, through oldest: PendingCursor? = nil,
    ) async throws(IndexingError<Failure>) -> (summary: TextSummary, paused: IndexPause?) {
        let start = ContinuousClock.now
        var paused: IndexPause?
        var read = 0, withText = 0
        guard let scoped = Self.scope(query, to: source) else { return (TextSummary(read: 0, withText: 0, unreadable: 0, duration: .zero), nil) }
        defer { (source as? any BatchAssetLookup)?.clearPrefetchedAssets() }
        let reader = text
        let turns = WorkQueue<Void>()
        for _ in 0..<Self.textReaders(cores: ProcessInfo.processInfo.activeProcessorCount, availableMemory: Self.availableMemory) { turns.push(()) }
        var unreadable = 0
        // A run of the newest unread stills at a time: in each, photos on the device first, then the ones only in iCloud.
        let unread = { [store] (cursor: PendingCursor?) throws(IndexError) in try store.pendingTextNewestFirst(scoped, after: cursor, limit: 256) }
        try await runs(of: scoped, through: oldest, downloading: network, pending: unread) { (run: Run) async throws(IndexingError<Failure>) in
            func pending(after cursor: PendingCursor?) throws(IndexError) -> (rows: [(rowID: Int64, record: PhotoRecord)], last: PendingCursor?) {
                let (rows, last) = Self.through(run.through, try store.pendingTextNewestFirst(scoped, after: cursor ?? run.after, limit: 256))
                return (rows.filter { scoped.containsRegion($0.record) }.map { ($0.rowID, $0.record) }, last)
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
                    // On a Mac, 32: iCloud fetches dominate; they stop scaling at about 12 at once, and reading uses the rest.
                    width: width, batch: 32,
                    preparePage: { records in await (source as? any BatchAssetLookup)?.prefetchAssets(ids: records.map(\.id), for: .job) },
                    shouldStop: pause.map { pause in
                        {
                            if paused != nil { return true }
                            defer { scheduled += 1 }
                            paused = pause(max(1, paged - scheduled))
                            return paused != nil
                        }
                    },
                    page: { (cursor: JobCursor?) throws(IndexError) in
                        let (rows, next) = try Self.page(plan, after: cursor, pending)
                        (scheduled, paged) = (0, rows.count)
                        return (rows.map { ($0.rowID, $0.record) }, next)
                    },
                    work: { (record: PhotoRecord) -> Result<String, Failure>? in
                        guard let image = await source.jobImage(for: record, side: reader.shortSide, network: downloads) else { return nil }
                        guard await turns.next() != nil else { return nil }
                        defer { turns.push(()) }
                        return await reader.text(in: image).map { .success($0) }
                    },
                    save: { answers throws(IndexError) in
                        try store.saveText(answers.map { ($0.rowID, $0.output) })
                        read += answers.count
                        withText += answers.count { !$0.output.isEmpty }
                        state.send(.readingText(read: read, withText: withText))
                    },
                )
                if paused != nil { break }
            }
            unreadable += left
            return paused == nil
        }
        return (TextSummary(read: read, withText: withText, unreadable: unreadable, duration: ContinuousClock.now - start, paused: paused), paused)
    }
}

/// Scores, by photo id, for the photos a job is about to download, asked once when its download round starts; nil keeps
/// the newest-first order.
package typealias Likely = @Sendable (_ candidates: [PhotoRecord]) async -> [String: Float]?

/// Where a job's paging stands: in the store's newest-first order, or at a place in a fixed order made for its downloads.
enum JobCursor: Sendable {
    case store(PendingCursor)
    case plan(Int)
}

extension Indexer {
    /// Every row `pending` pages, in its order (newest first).
    func allPending(
        _ pending: (PendingCursor?) throws(IndexError) -> (rows: [(rowID: Int64, record: PhotoRecord)], last: PendingCursor?),
    ) throws(IndexingError<Failure>) -> [(rowID: Int64, record: PhotoRecord)] {
        var all = [(rowID: Int64, record: PhotoRecord)]()
        var cursor: PendingCursor?
        while true {
            if Task.isCancelled { throw .cancelled }
            let next = try indexed { () throws(IndexError) in try pending(cursor) }
            all += next.rows
            guard let last = next.last else { return all }
            cursor = last
        }
    }

    /// Where the newest `count` stills of `scoped` end, read or not: the last one's place in the newest-first order, or nil
    /// when `scoped` holds no more than `count`, so a job reads them all.
    package static func oldest(ofNewest count: Int, in scoped: PhotoQuery, _ store: any IndexStore<IndexError>) throws(IndexError) -> PendingCursor? {
        var seen = 0
        var cursor: PendingCursor?
        while true {
            if Task.isCancelled { throw .cancelled }
            let rows = try store.stillsNewestFirst(scoped, after: cursor, limit: 1024)
            guard let last = rows.last else { return nil }
            for row in rows where scoped.containsRegion(row.record) {
                seen += 1
                if seen >= count { return row.cursor }
            }
            cursor = last.cursor
        }
    }

    /// How many unread stills a job that downloads reads before it goes on to older ones. Inside a run the photos on the
    /// device come first and the downloads after, so with one run over a whole library every old photo on the device
    /// would be read before the first recent one that needs a download.
    package static var jobRun: Int { 1_000 }

    /// A stretch of a job's unread stills in the newest-first order: those after `after`, down to `through`; nil is the
    /// newest still, and the oldest.
    struct Run {
        var after: PendingCursor?
        var through: PendingCursor?
    }

    /// Where the run of `jobRun` unread stills after `after` ends: its last still's place, or nil when no more than
    /// that are left down to `oldest`, so the run takes them all. `pending` pages the job's unread stills newest first.
    static func end(
        ofRunAfter after: PendingCursor?, through oldest: PendingCursor?, in scoped: PhotoQuery,
        _ pending: (PendingCursor?) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)],
    ) throws(IndexError) -> PendingCursor? {
        var seen = 0
        var cursor = after
        var end: PendingCursor?
        while true {
            if Task.isCancelled { throw .cancelled }
            let (rows, last) = through(oldest, try pending(cursor))
            for row in rows where scoped.containsRegion(row.record) {
                // One more than a run holds: the run before it ends at its own last still.
                if seen == jobRun { return end }
                seen += 1
                end = row.cursor
            }
            guard let last else { return nil }
            cursor = last
        }
    }

    /// Gives `body` the job's unread stills down to `oldest`, a run of `jobRun` at a time, newest run first, until it
    /// answers false; `pending` pages them newest first. A still a run could not read stays behind it, for the next
    /// job. A job that downloads nothing reads them in one run: its order is newest first either way.
    func runs(
        of scoped: PhotoQuery, through oldest: PendingCursor?, downloading: Bool,
        pending: (PendingCursor?) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)],
        _ body: (Run) async throws(IndexingError<Failure>) -> Bool,
    ) async throws(IndexingError<Failure>) {
        guard downloading else {
            _ = try await body(Run(after: nil, through: oldest))
            return
        }
        var after: PendingCursor?
        while true {
            let end = try indexed { () throws(IndexError) in try Self.end(ofRunAfter: after, through: oldest, in: scoped, pending) }
            guard try await body(Run(after: after, through: end ?? oldest)), let end else { return }
            after = end
        }
    }

    /// A page of rows that come newest first, cut at `oldest`, and where paging goes on from: the last row kept, so a page
    /// holding none ends the paging (a job stops at a nil place, before the rows that come with it).
    package static func through(
        _ oldest: PendingCursor?, _ rows: [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)],
    ) -> (rows: [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)], last: PendingCursor?) {
        guard let oldest else { return (rows, rows.last?.cursor) }
        let kept = Array(rows.prefix { ($0.cursor.creationDate, $0.cursor.rowID) >= (oldest.creationDate, oldest.rowID) })
        return (kept, kept.last?.cursor)
    }

    /// How many rows `pending` pages, newest first, at `oldest` or newer and inside `scoped`'s region.
    package static func count(
        through oldest: PendingCursor?, in scoped: PhotoQuery,
        _ pending: (PendingCursor?) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)],
    ) throws(IndexError) -> Int {
        var count = 0
        var cursor: PendingCursor?
        while true {
            if Task.isCancelled { throw .cancelled }
            let (rows, last) = through(oldest, try pending(cursor))
            count += rows.count { scoped.containsRegion($0.record) }
            guard let last else { return count }
            cursor = last
        }
    }

    /// `rows` with the highest `score` first. Equal scores, and the photos with none (not embedded yet), which come after
    /// every scored photo, keep the order they came in.
    static func likelyFirst(
        _ rows: [(rowID: Int64, record: PhotoRecord)], score: (PhotoRecord) -> Float?,
    ) -> [(rowID: Int64, record: PhotoRecord)] {
        rows.enumerated()
            .map { (offset: $0.offset, row: $0.element, score: score($0.element.record)) }
            .sorted { a, b in
                switch (a.score, b.score) {
                case let (x?, y?) where x != y: x > y
                case (.some, nil): true
                case (nil, .some): false
                default: a.offset < b.offset
                }
            }
            .map(\.row)
    }

    /// The next page of a job: from `plan` when there is one, else from the store through `pending`.
    static func page(
        _ plan: [(rowID: Int64, record: PhotoRecord)]?, after cursor: JobCursor?,
        _ pending: (PendingCursor?) throws(IndexError) -> (rows: [(rowID: Int64, record: PhotoRecord)], last: PendingCursor?),
    ) throws(IndexError) -> (rows: [(rowID: Int64, record: PhotoRecord)], last: JobCursor?) {
        if let plan {
            let start = if case .plan(let index) = cursor { index } else { 0 }
            let end = min(start + 256, plan.count)
            return (Array(plan[start..<end]), end > start ? .plan(end) : nil)
        }
        let after: PendingCursor? = if case .store(let last) = cursor { last } else { nil }
        let next = try pending(after)
        return (next.rows, next.last.map(JobCursor.store))
    }

    /// What the screenshot head's batch holds: a labelling page asks for no more.
    static var categoryPage: Int { 512 }

    /// Puts every photo into its auto album over stored vectors, no pixels: screenshots through
    /// `screenshots` (Music, twitter_post, Receipt…), other photos through `photoHead` (Food, People,
    /// Nature…). A photo that head calls a screenshot, one saved without the flag, goes to the
    /// screenshot head too. Without a screenshot labeler nothing is labelled. A few milliseconds per
    /// 512 photos.
    public func labelCategories(
        screenshots: (any CategoryLabeling)?, photoHead: (any CategoryLabeling)?, heard: (@Sendable () -> Void)? = nil,
    ) async throws(IndexingError<Failure>) -> Int {
        guard let screenshots else { return 0 }
        let version = screenshots.revision + (photoHead.map { "|\($0.revision)" } ?? "")
        var labelled = 0
        var after: Int64 = 0
        while true {
            if Task.isCancelled { throw .cancelled }
            let pending = try indexed { () throws(IndexError) in
                try store.pendingCategories(version: version, screenshotsOnly: photoHead == nil, after: after, limit: Self.categoryPage)
            }
            guard let last = pending.last else { return labelled }
            after = last.rowID
            let split = try await Self.labelPhotos(pending, photoHead: photoHead)
            defer { heard?() }
            var saved = split.saved
            let screens = split.screens
            if !screens.isEmpty {
                let labels: [PoolCategories.CategoryLabel?]
                do throws(CategoryError) {
                    labels = try await screenshots.labels(for: screens.map(\.vector))
                } catch {
                    if Task.isCancelled { throw .cancelled }
                    throw .screenshotLabeler(error)
                }
                saved += zip(screens, labels).compactMap { item, label in label.map { (item.rowID, $0) } }
            }
            guard !saved.isEmpty else { continue }
            try indexed { () throws(IndexError) in try store.saveCategories(saved, version: version) }
            labelled += saved.count
        }
    }

    /// Asks the photo head about the batch's photos at once: what it keeps, and what goes to the screenshot head.
    static func labelPhotos(
        _ pending: [(rowID: Int64, isScreenshot: Bool, vector: [Float])], photoHead: (any CategoryLabeling)?,
    ) async throws(IndexingError<Failure>) -> (saved: [(rowID: Int64, label: PoolCategories.CategoryLabel)], screens: [(rowID: Int64, vector: [Float])]) {
        var photoLabels: IndexingIterator<[PoolCategories.CategoryLabel?]>
        do throws(CategoryError) {
            photoLabels = try await (photoHead?.labels(for: pending.filter { !$0.isScreenshot }.map(\.vector)) ?? []).makeIterator()
        } catch {
            throw .photoLabeler(error)
        }
        var saved = [(rowID: Int64, label: PoolCategories.CategoryLabel)]()
        var screens = [(rowID: Int64, vector: [Float])]()
        for item in pending {
            let photoLabel = item.isScreenshot ? nil : photoLabels.next() ?? nil
            if let label = photoHeadLabel(isScreenshot: item.isScreenshot, photoLabel) {
                saved.append((item.rowID, label))
            } else {
                screens.append((item.rowID, item.vector))
            }
        }
        return (saved, screens)
    }

    /// The photo head's label when it keeps the photo; nil sends the photo to the screenshot head: a
    /// screenshot, a vector the photo head cannot label, or a photo it is sure shows a screen.
    static func photoHeadLabel(isScreenshot: Bool, _ label: PoolCategories.CategoryLabel?) -> PoolCategories.CategoryLabel? {
        guard !isScreenshot, let label, !(label.category == PoolCategories.CategoryLabel.screenshot && label.inPool) else { return nil }
        return label
    }
}

extension Indexer {
    /// `work`'s value, or nil as soon as the caller is cancelled or `limit` passes; `work` is then cancelled and finishes on its own.
    package static func unlessCancelled<T: Sendable>(within limit: Duration? = nil, _ work: @escaping @Sendable () async -> T) async -> T? {
        let answer = Mutex<CheckedContinuation<T?, Never>?>(nil)
        let task = Mutex<Task<Void, Never>?>(nil)
        let finish = { @Sendable (value: T?) in answer.withLock { $0.take() }?.resume(returning: value) }
        let timer = limit.map { limit in
            Task {
                guard (try? await Task.sleep(for: limit)) != nil else { return }
                finish(nil)
                task.withLock { $0 }?.cancel()
            }
        }
        defer { timer?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.withLock { $0 = continuation }
                // A caller cancelled before this ran had its handler run first, when there was no work to cancel.
                guard !Task.isCancelled else {
                    finish(nil)
                    return
                }
                task.withLock { $0 = Task { finish(await work()) } }
                // Cancelled between the two: the handler may have found no work yet.
                if Task.isCancelled {
                    finish(nil)
                    task.withLock { $0 }?.cancel()
                }
            }
        } onCancel: {
            finish(nil)
            task.withLock { $0 }?.cancel()
        }
    }

    private static func loadEncoders(_ embedding: any EmbeddingBackend<Failure>, count: Int) async -> Result<[any ImageEncoding<Failure>], Failure> {
        await StepLog.timed("Loading the model") { () async -> Result<[any ImageEncoding<Failure>], Failure> in
            do throws(Failure) { return .success(try await embedding.imageEncoders(count: count)) } catch { return .failure(error) }
        }
    }

    /// An index call inside a pass, its error reported as the pass's.
    private func indexed<T>(_ body: () throws(IndexError) -> T) throws(IndexingError<Failure>) -> T {
        if Task.isCancelled { throw .cancelled }
        do throws(IndexError) { return try body() } catch .cancelled { throw .cancelled } catch { throw .index(error) }
    }
}
