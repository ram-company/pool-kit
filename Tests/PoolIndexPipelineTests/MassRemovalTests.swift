import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolModels
import PoolSources
import Synchronization
import Testing

/// A source whose listings come from a script, one per read; the last repeats.
final class ScriptedSource: AssetSource {
    let id = "memory"
    let listings: Mutex<[[String]]>
    let reads = Mutex(0)

    init(_ listings: [[String]]) {
        self.listings = Mutex(listings)
    }

    func requireAccess() throws(SourceError) { }

    func assets() async throws(SourceError) -> [PhotoRecord] {
        let ids = listings.withLock { listings in listings.count > 1 ? listings.removeFirst() : listings[0] }
        reads.withLock { $0 += 1 }
        return ids.map { record($0, date: 1) }
    }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }
}

/// A whole listing that would remove most of a source's photos is saved only when a second read names the same photos.
struct MassRemovalTests {
    let store = InMemoryIndexStore()
    static let library = (0..<200).map { "photo-\($0)" }

    func pass(_ source: ScriptedSource) async throws -> SyncSummary? {
        try await Indexer(store: store, embedding: ColorBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
            .update(sources: [source]).sync[source.id]
    }

    func held() throws -> Int { try store.photoIDs(source: "memory").count }

    @Test func aShortListingThatIsNotReadAgainIsRefused() async throws {
        _ = try await pass(ScriptedSource([Self.library]))
        let source = ScriptedSource([Array(Self.library.prefix(10)), Self.library])

        await #expect(throws: IndexingError<ModelError>.self) { try await pass(source) }
        #expect(try held() == 200)
        #expect(source.reads.withLock { $0 } == 2)
    }

    @Test func aShortListingReadTwiceIsSaved() async throws {
        _ = try await pass(ScriptedSource([Self.library]))
        let source = ScriptedSource([Array(Self.library.prefix(10))])

        #expect(try await pass(source)?.deleted == 190)
        #expect(try held() == 10)
        #expect(source.reads.withLock { $0 } == 2)
    }

    @Test func aRemovalBelowTheBarIsReadOnce() async throws {
        _ = try await pass(ScriptedSource([Self.library]))
        let fewer = ScriptedSource([Array(Self.library.prefix(110))])
        #expect(try await pass(fewer)?.deleted == 90)
        #expect(fewer.reads.withLock { $0 } == 1)

        let small = InMemoryIndexStore()
        _ = try await Indexer(store: small, embedding: ColorBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
            .update(sources: [ScriptedSource([Array(Self.library.prefix(150))])])
        let emptied = ScriptedSource([[]])
        _ = try await Indexer(store: small, embedding: ColorBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
            .update(sources: [emptied])
        #expect(emptied.reads.withLock { $0 } == 2)
    }
}
