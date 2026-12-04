import CoreGraphics
import Foundation
import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolModels
import PoolSources
import PoolSourcesTesting
import Synchronization
import Testing

/// Dated photos in memory that count their listing ahead and as it goes, 500 at a time.
struct CountingSource: CountedListing {
    let base: InMemoryAssetSource

    init(count: Int) {
        base = InMemoryAssetSource(records: (0..<count).map { record("photo-\($0)", date: Double($0) * 60) }, images: [:])
    }

    var id: String { base.id }
    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func listingCount() async -> Int { base.records.count }

    func assets(reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void) async throws(SourceError) -> [PhotoRecord] {
        for count in stride(from: 500, through: base.records.count, by: 500) { listed(count) }
        return try await base.assets()
    }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }
}

/// A source whose listing runs until its pass is stopped.
struct StalledSource: AssetSource {
    let started: AsyncStream<Void>.Continuation

    var id: String { "memory" }
    func requireAccess() throws(SourceError) { }

    func assets() async throws(SourceError) -> [PhotoRecord] {
        started.yield()
        try? await Task.sleep(for: .seconds(60))
        return []
    }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }
}

/// A source whose count ahead blocks in a synchronous call until released, as a PhotoKit fetch that never answers.
final class BlockedCountSource: CountedListing {
    private let gate = DispatchSemaphore(value: 0)
    let base = InMemoryAssetSource(records: [record("photo-0", date: 0)], images: [:])

    var id: String { base.id }
    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func listingCount() async -> Int { block() }

    func assets(reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void) async throws(SourceError) -> [PhotoRecord] {
        try await base.assets()
    }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }

    private func block() -> Int {
        gate.wait()
        return 1
    }

    func release() {
        for _ in 0..<4 { gate.signal() }
    }
}

/// A backend that counts its model loads; with `held`, a load waits for `release()` whatever cancels it, as a Core ML load does.
struct LoadingBackend: EmbeddingBackend {
    final class Loads: Sendable {
        private let state: Mutex<(count: Int, held: Bool, started: [CheckedContinuation<Void, Never>], waiting: [CheckedContinuation<Void, Never>])>

        init(held: Bool = false) {
            state = Mutex((0, held, [], []))
        }

        var count: Int { state.withLock { $0.count } }

        func load() async {
            await withCheckedContinuation { continuation in
                let (started, held) = state.withLock { state in
                    state.count += 1
                    if state.held { state.waiting.append(continuation) }
                    defer { state.started = [] }
                    return (state.started, state.held)
                }
                for waiter in started { waiter.resume() }
                if !held { continuation.resume() }
            }
        }

        /// Returns once a load has started.
        func started() async {
            await withCheckedContinuation { continuation in
                let started = state.withLock { state in
                    if state.count == 0 { state.started.append(continuation) }
                    return state.count > 0
                }
                if started { continuation.resume() }
            }
        }

        func release() {
            let waiting = state.withLock { state in
                state.held = false
                defer { state.waiting = [] }
                return state.waiting
            }
            for waiter in waiting { waiter.resume() }
        }
    }

    let loads: Loads

    var imageSide: CGFloat { 64 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        await loads.load()
        return ColorBackend.Encoder()
    }

    func embed(text: String) async throws(ModelError) -> [Float] { [0, 0, 0] }
}

/// What a pass tells its watchers while it lists and saves the library, and what it leaves loading when it ends.
struct ListingStatusTests {
    @Test func theStatusNeverGoesBackToTheListingOnceTheSavesStart() async throws {
        let indexer = Indexer(store: InMemoryIndexStore(), embedding: ColorBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
        let heard = Mutex<[IndexStatus]>([])
        let updates = indexer.updates
        let watching = Task { for await status in updates { heard.withLock { $0.append(status) } } }
        _ = try await indexer.update(sources: [CountingSource(count: 5_000)])
        watching.cancel()
        let statuses = heard.withLock { $0 }
        let firstSave = try #require(statuses.firstIndex { if case .savingLibrary = $0 { true } else { false } })
        #expect(statuses[..<firstSave].contains { if case .readingLibrary(_?) = $0 { true } else { false } })
        #expect(!statuses[firstSave...].contains { if case .readingLibrary = $0 { true } else { false } })
    }

    @Test func aStopWhileTheModelLoadsBehindTheListingLetsTheIndexerGo() async throws {
        let loads = LoadingBackend.Loads(held: true)
        defer { loads.release() }
        let listing = AsyncStream.makeStream(of: Void.self)
        weak var released: Indexer<ModelError>?
        let pass: Task<IndexSummary, any Error>
        do {
            let indexer = Indexer(store: InMemoryIndexStore(), embedding: LoadingBackend(loads: loads), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
            released = indexer
            var options = Indexer<ModelError>.Options()
            options.loadsModelWhileListing = true
            pass = Task { [options] in try await indexer.update(sources: [StalledSource(started: listing.continuation)], options: options) }
        }
        for await _ in listing.stream { break }
        await loads.started()
        pass.cancel()
        _ = await pass.result
        // The load still waits, holding the backend alone.
        #expect(released == nil)
    }

    @Test func aPassWithNothingNewToEmbedLoadsNoModelBehindItsListing() async throws {
        let store = InMemoryIndexStore()
        let loads = LoadingBackend.Loads()
        let source = HistorySource(["a", "b"])
        var options = Indexer<ModelError>.Options()
        options.loadsModelWhileListing = true
        func pass() async throws -> IndexSummary {
            try await Indexer(store: store, embedding: LoadingBackend(loads: loads), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
                .update(sources: [source], options: options)
        }
        // The first pass finds both photos unreadable, which leaves nothing to embed and the source's change position saved.
        _ = try await pass()
        let first = loads.count
        #expect(try await pass().embedded == 0)
        #expect(loads.count == first)
    }

    @Test func aCountAheadThatNeverAnswersIsGivenUpAtItsTimeLimit() async throws {
        let source = BlockedCountSource()
        let releasing = Task { try? await Task.sleep(for: .seconds(5)); source.release() }
        defer { releasing.cancel(); source.release() }
        var options = Indexer<ModelError>.Options()
        options.listingCountLimit = .milliseconds(200)
        let indexer = Indexer(store: InMemoryIndexStore(), embedding: ColorBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
        let start = ContinuousClock.now
        _ = try await indexer.update(sources: [source], options: options)
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func aStopEndsAPassWhoseCountAheadNeverAnswers() async throws {
        let source = BlockedCountSource()
        let releasing = Task { try? await Task.sleep(for: .seconds(5)); source.release() }
        defer { releasing.cancel(); source.release() }
        let indexer = Indexer(store: InMemoryIndexStore(), embedding: ColorBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
        let start = ContinuousClock.now
        let pass = Task { try await indexer.update(sources: [source]) }
        try await Task.sleep(for: .milliseconds(100))
        pass.cancel()
        _ = await pass.result
        #expect(ContinuousClock.now - start < .seconds(2))
    }
}
