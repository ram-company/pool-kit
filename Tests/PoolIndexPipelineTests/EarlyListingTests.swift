import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolModels
import PoolSearch
@_spi(PoolCLI) import PoolSources
import PoolSourcesTesting
import Synchronization
import Testing

/// A plain source that notes the order its images are asked for in.
final class LoadOrderSource: AssetSource {
    let id = "memory"
    let records: [PhotoRecord]
    let image: CGImage
    let loaded = Mutex<[String]>([])

    init(records: [PhotoRecord], image: CGImage) {
        self.records = records
        self.image = image
    }

    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { records }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        loaded.withLock { $0.append(asset.id) }
        return image
    }
}

/// Embeds as `ColorBackend` does, once `gate` is opened.
struct HeldBackend: EmbeddingBackend {
    final class Gate: Sendable {
        private let state = Mutex<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

        func open() {
            let waiting = state.withLock { state in
                state.open = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for waiter in waiting { waiter.resume() }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                let open = state.withLock { state in
                    if !state.open { state.waiting.append(continuation) }
                    return state.open
                }
                if open { continuation.resume() }
            }
        }
    }

    let gate: Gate

    var imageSide: CGFloat { 64 }
    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { Encoder(gate: gate) }
    func embed(text: String) async throws(ModelError) -> [Float] { [0, 0, 0] }

    struct Encoder: ImageEncoding {
        let gate: Gate
        var batchSize: Int { 2 }

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            await gate.wait()
            return images.map(ColorBackend.Encoder.color)
        }
    }
}

/// Polls `condition` until it holds, for two seconds at most, and says whether it did.
func eventually(_ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition() {
        guard ContinuousClock.now < deadline, (try? await Task.sleep(for: .milliseconds(2))) != nil else { return false }
    }
    return true
}

/// A first index hands its library's photos to the index as it lists them, and embeds them beside the listing.
struct EarlyListingTests {
    let store = InMemoryIndexStore()
    let red: CGImage, green: CGImage

    init() throws {
        red = try image(red: 1, green: 0, blue: 0)
        green = try image(red: 0, green: 1, blue: 0)
    }

    /// Photos `p<count>` down to `p1`, taken at second `count` down to 1.
    static func newestFirst(_ count: Int) -> [PhotoRecord] {
        (1...count).reversed().map { record("p\($0)", date: Double($0)) }
    }

    /// Photos taken from second `from` on and before second `before`.
    static func taken(from: Double? = nil, before: Double) -> PhotoQuery {
        var query = PhotoQuery()
        query.from = from.map(Date.init(timeIntervalSince1970:))
        query.to = Date(timeIntervalSince1970: before)
        return query
    }

    func source(_ records: [PhotoRecord], run: Int = 2) -> RunsSource {
        RunsSource(records: records, run: run, images: Dictionary(uniqueKeysWithValues: records.map { ($0.id, red) }))
    }

    func indexer(_ backend: some EmbeddingBackend<ModelError> = ColorBackend()) -> Indexer<ModelError> {
        Indexer(store: store, embedding: backend, text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
    }

    var embedded: Int { store.photos.count { $0.vector != nil } }

    @Test func theFirstPhotosAreEmbeddedWhileTheLibraryIsStillListed() async throws {
        struct Seen: Sendable {
            var embedded = false
            var reach = ListingReach.none
            var progress: IndexProgress?
        }
        let seen = Mutex(Seen())
        var source = source(Self.newestFirst(6))
        source.between = { [store] handed in
            guard handed == 2 else { return nil }
            // The listing goes no further until its first run has its vectors.
            let embedded = await eventually { store.photos.count { $0.vector != nil } == 2 }
            seen.withLock { $0 = Seen(embedded: embedded, reach: (try? store.listingReach(source: "memory")) ?? .none, progress: try? store.progress()) }
            return nil
        }
        let indexer = indexer()
        let heard = Mutex<[IndexStatus]>([])
        let updates = indexer.updates
        let watching = Task { for await status in updates { heard.withLock { $0.append(status) } } }
        let summary = try await indexer.update(sources: [source])
        watching.cancel()

        let midway = seen.withLock { $0 }
        #expect(midway.embedded)
        #expect(midway.reach == .open(ListingReach.Open(after: Date(timeIntervalSince1970: 5), expected: 6)))
        #expect(midway.progress?.total == 6)
        #expect(midway.progress?.isComplete == false)

        #expect(summary.embedded == 6)
        #expect(summary.sync["memory"] == SyncSummary(inserted: 6, updated: 0, deleted: 0, total: 6))
        #expect(summary.progress == IndexProgress(total: 6, embedded: 6, failed: 0, located: 0))
        #expect(try store.listingReach(source: "memory") == .whole)
        #expect(indexer.status == .ready(summary.progress))
        // Once the embedding has spoken, the listing beside it says nothing more.
        let statuses = heard.withLock { $0 }
        let first = try #require(statuses.firstIndex { if case .embedding = $0 { true } else { false } })
        #expect(statuses[first...].allSatisfy { status in
            switch status {
            case .embedding, .ready: true
            default: false
            }
        })
    }

    @Test func aListingCutShortKeepsWhatItHandedOverAndIsNotComplete() async throws {
        var source = source(Self.newestFirst(6))
        source.between = { [store] handed in
            guard handed == 2, await eventually({ store.photos.count { $0.vector != nil } == 2 }) else { return nil }
            return .unreadable("The library stopped answering.")
        }
        await #expect(throws: IndexingError<ModelError>.source(.unreadable("The library stopped answering."))) {
            try await indexer().update(sources: [source])
        }
        // Every photo the index holds has its vector, and the index is still not complete: its listing is not whole.
        #expect(store.photos.map(\.record.id) == ["p6", "p5"])
        #expect(embedded == 2)
        let progress = try store.progress()
        #expect((progress.total, progress.embedded, progress.isComplete) == (6, 2, false))
        #expect(try store.listingReach(source: "memory") == .open(ListingReach.Open(after: Date(timeIntervalSince1970: 5), expected: 6)))
        #expect(try store.listingReach(source: "memory").covers(from: Date(timeIntervalSince1970: 5.5)))
        #expect(try !store.listingReach(source: "memory").covers(from: Date(timeIntervalSince1970: 5)))

        source.between = { _ in nil }
        let summary = try await indexer().update(sources: [source])
        #expect(summary.embedded == 4)
        #expect(summary.sync["memory"] == SyncSummary(inserted: 4, updated: 0, deleted: 0, total: 6))
        #expect(summary.progress.isComplete)
        #expect(try store.listingReach(source: "memory") == .whole)
    }

    @Test func aSourceWithoutACountAheadIsNotCompleteBeforeItsListingIsWhole() throws {
        _ = try store.addListed([record("only", date: 1)], source: "memory", reach: ListingReach.Open(after: nil, expected: nil))
        let row = try #require(store.photo(id: "only")?.rowID)
        try store.saveEmbeddings([(row, [1, 0, 0])], failures: [])
        #expect(try !store.progress().isComplete)
        #expect(try !store.listingReach(source: "memory").covers(from: .distantFuture))
    }

    @Test func aPassStartsWithThePhotosAskedThenTakesTheRestNewestFirst() async throws {
        let source = LoadOrderSource(records: Self.newestFirst(6), image: red)
        var options = Indexer<ModelError>.Options()
        options.localWorkers = 1
        let asked = Self.taken(from: 2, before: 4)
        options.startingWith = { asked }
        let summary = try await indexer().update(sources: [source], options: options)
        #expect(summary.embedded == 6)
        #expect(source.loaded.withLock { $0 } == ["p3", "p2", "p6", "p5", "p4", "p1"])
    }

    @Test func aLimitCountsInTheOrderAsked() async throws {
        let source = LoadOrderSource(records: Self.newestFirst(6), image: red)
        var options = Indexer<ModelError>.Options()
        options.localWorkers = 1
        options.limit = 3
        let asked = Self.taken(before: 3)
        options.startingWith = { asked }
        let summary = try await indexer().update(sources: [source], options: options)
        #expect(summary.embedded == 3)
        #expect(source.loaded.withLock { $0 } == ["p2", "p1", "p6"])
    }

    @Test func aFirstListingReadsThePhotosAskedAheadOfTheRest() async throws {
        let source = source(Self.newestFirst(10))
        var options = Indexer<ModelError>.Options()
        options.localWorkers = 1
        let asked = Self.taken(before: 3)
        options.startingWith = { asked }
        let summary = try await indexer().update(sources: [source], options: options)
        #expect(summary.embedded == 10)
        #expect(source.log.starts.withLock { $0 } == [ListingStart(to: Date(timeIntervalSince1970: 3))])
        // The two oldest photos are the first to be loaded, though the listing reads them last.
        #expect(source.log.loaded.withLock { Array($0.prefix(2)) } == ["p2", "p1"])
        #expect(summary.sync["memory"] == SyncSummary(inserted: 10, updated: 0, deleted: 0, total: 10))
    }

    @Test func aPassUnderWayTurnsToThePhotosAskedForNext() async throws {
        let source = source(Self.newestFirst(600), run: 300)
        var options = Indexer<ModelError>.Options()
        options.localWorkers = 1
        let asked = Self.taken(before: 11)
        // Asked only once the pass has started on the newest photos.
        options.startingWith = { [log = source.log] in log.loaded.withLock { $0.isEmpty } ? nil : asked }
        let summary = try await indexer().update(sources: [source], options: options)
        #expect(summary.embedded == 600)
        let order = source.log.loaded.withLock { $0 }
        let places = (1...10).compactMap { order.firstIndex(of: "p\($0)") }
        // Without the turn they would be the last ten of the six hundred.
        #expect(places.count == 10)
        #expect(places.allSatisfy { $0 < 330 })
        #expect(Set(order).count == 600 && order.count == 600)
    }

    @Test func aPhotoEditedWhileItsOldPixelsWereInALaneIsEmbeddedFromItsNewOnes() async throws {
        // A first index that was cut short left `edited` in the index, with the pixels it had then.
        var before = record("edited", date: 1)
        before.contentSignature = "before"
        _ = try store.addListed([before], source: "memory", reach: ListingReach.Open(after: nil, expected: 2))
        var after = before
        after.contentSignature = "after"
        var source = source([record("newer", date: 2), after], run: 1)
        let gate = HeldBackend.Gate()
        // Lets the encoder go if the listing never gets to its second run, so a broken pass fails instead of hanging.
        let watchdog = Task { if (try? await Task.sleep(for: .seconds(5))) != nil { gate.open() } }
        defer { watchdog.cancel() }
        source.between = { [log = source.log, green] _ in
            // The lanes hold the red pixels of before; the photo turns green before the listing reaches it.
            _ = await eventually { log.loaded.withLock { $0.contains("edited") } }
            log.images.withLock { $0["edited"] = green }
            return nil
        }
        source.after = { handed in if handed == 2 { gate.open() } }
        var options = Indexer<ModelError>.Options()
        options.localWorkers = 1
        let summary = try await indexer(HeldBackend(gate: gate)).update(sources: [source], options: options)
        #expect(store.photo(id: "edited")?.record.contentSignature == "after")
        #expect(store.photo(id: "edited")?.vector == [0, 1, 0])
        #expect(source.log.loaded.withLock { $0.count { $0 == "edited" } } == 2)
        #expect(summary.progress.isComplete)
        #expect(summary.embedded == 2)
    }

    @Test func theLanesGoOnWithTheListingAfterTheyRanAheadOfItIntoOlderPhotos() async throws {
        // A first index that was cut short left an old photo in the index, far below where the new listing starts.
        _ = try store.addListed([record("p1", date: 1)], source: "memory", reach: ListingReach.Open(after: nil, expected: 6))
        let caughtUp = Mutex<[Int: Bool]>([:])
        var source = source(Self.newestFirst(6))
        source.between = { [store] handed in
            // With the listing held, the lanes embed its run and then the old photo: their place is now below every run to come.
            let through = handed == 2 ? ["p6", "p5", "p1"] : ["p4", "p3"]
            let done = await eventually { through.allSatisfy { store.photo(id: $0)?.vector != nil } }
            caughtUp.withLock { $0[handed] = done }
            return nil
        }
        var options = Indexer<ModelError>.Options()
        options.localWorkers = 1
        let summary = try await indexer().update(sources: [source], options: options)
        // The second run had its vectors while the listing was still held, not only once it had ended.
        #expect(caughtUp.withLock { $0 } == [2: true, 4: true])
        #expect(summary.embedded == 6)
        #expect(summary.progress.isComplete)
    }

    @Test func aModelThatCannotLoadStillLeavesTheLibraryListed() async throws {
        struct NoModel: EmbeddingBackend {
            var imageSide: CGFloat { 64 }
            func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { throw .loadFailed("no model") }
            func embed(text: String) async throws(ModelError) -> [Float] { [] }
        }
        await #expect(throws: IndexingError<ModelError>.failed(.loadFailed("no model"))) {
            try await indexer(NoModel()).update(sources: [source(Self.newestFirst(6))])
        }
        #expect(store.photos.count == 6)
        #expect(try store.listingReach(source: "memory") == .whole)
    }

    @Test func anEmptyLibraryLoadsNoModel() async throws {
        let loads = LoadingBackend.Loads()
        let indexer = indexer(LoadingBackend(loads: loads))
        let heard = Mutex<[IndexStatus]>([])
        let updates = indexer.updates
        let watching = Task { for await status in updates { heard.withLock { $0.append(status) } } }
        let summary = try await indexer.update(sources: [source([])])
        watching.cancel()
        #expect(loads.count == 0)
        #expect((summary.embedded, summary.encoders) == (0, 0))
        #expect(try store.listingReach(source: "memory") == .whole)
        #expect(!heard.withLock { $0 }.contains { if case .embedding = $0 { true } else { false } })
    }

    @Test func onceTheListingHasEndedTheIndexIsCountedOnceAndThePassAddsItsOwn() {
        let reads = Mutex(0)
        let after = ProgressAfterListing()
        func progress(embedded: Int, failed: Int, index: IndexProgress?) -> IndexProgress? {
            after.progress(embedded: embedded, failed: failed) {
                reads.withLock { $0 += 1 }
                return index.map { ProgressAfterListing.Counted(progress: $0, embedded: embedded, failed: failed) }
            }
        }
        // A count that cannot be read gives nothing, and is asked again at the next report.
        #expect(progress(embedded: 10, failed: 0, index: nil) == nil)
        // The index held 40 vectors of 100 photos when the pass had embedded 12 of them: an earlier pass made the rest.
        let counted = IndexProgress(total: 100, embedded: 40, failed: 2, located: 7)
        #expect(progress(embedded: 12, failed: 1, index: counted) == counted)
        // From then on the pass's own counts move it, whatever the index would say.
        let later = IndexProgress(total: 999, embedded: 999, failed: 999, located: 999)
        #expect(progress(embedded: 60, failed: 3, index: later) == IndexProgress(total: 100, embedded: 88, failed: 4, located: 7))
        #expect(progress(embedded: 70, failed: 3, index: later) == IndexProgress(total: 100, embedded: 98, failed: 4, located: 7))
        #expect(reads.withLock { $0 } == 2)
    }
}
