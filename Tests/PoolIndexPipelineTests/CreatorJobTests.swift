import CoreGraphics
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolModels
import PoolSearch
@_spi(PoolCLI) import PoolSources
import Synchronization
import Testing

/// A source that names the app of `answered` at once and holds every other read until it is stopped,
/// then answers as the Photos source does for a read it gave up on.
private final class StoppableCreators: AssetSource {
    let id = "memory"
    let answered: Set<String>
    let waiting = Mutex(0)

    init(answered: Set<String>) {
        self.answered = answered
    }

    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { [] }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }

    func creator(for id: String, network: Bool) async -> CreatorRead {
        if answered.contains(id) { return .app("com.example.camera") }
        waiting.withLock { $0 += 1 }
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        return .unreadable
    }
}

struct CreatorJobTests {
    @Test(.timeLimit(.minutes(1))) func aStoppedReadKeepsWhatItReadAndLeavesTheRestPending() async throws {
        let records = (0..<6).map { record("p\($0)", date: Double($0)) }
        let source = StoppableCreators(answered: ["p0", "p1"])
        let store = InMemoryIndexStore()
        _ = try store.sync(records, source: source.id)
        let indexer = Indexer(store: store, embedding: ColorBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))

        let read = Task { try await indexer.readCreators(source: source, query: PhotoQuery(), network: false) }
        while source.waiting.withLock({ $0 }) < 4 { try await Task.sleep(for: .milliseconds(10)) }
        read.cancel()
        await #expect(throws: IndexingError<ModelError>.cancelled) { try await read.value }

        var everyPhoto = PhotoQuery()
        everyPhoto.sources = [source.id]
        let pending = try store.pendingCreators(everyPhoto, depth: 1, after: 0, limit: 10).map(\.record.id)
        #expect(Set(pending) == ["p2", "p3", "p4", "p5"])
    }
}
