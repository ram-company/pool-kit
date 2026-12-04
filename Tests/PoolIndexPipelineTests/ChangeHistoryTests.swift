import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolModels
import PoolSources
import Synchronization
import Testing

/// A source with a history of its changes: each change raises its revision and names the photo it touched.
final class HistorySource: AssetSource {
    struct State {
        var photos: [String: PhotoRecord]
        var revision = 0
        var touched: [(revision: Int, id: String)] = []
        var listings = 0
        var keepsHistory = true
        /// Deleted and added as soon as a listing has been read.
        var deletedAfterListing: String?
        var addedAfterListing: String?
        /// Ids the history leaves out though they changed.
        var forgotten: Set<String> = []
    }

    let id = "memory"
    let state: Mutex<State>

    init(_ ids: [String]) {
        state = Mutex(State(photos: Dictionary(uniqueKeysWithValues: ids.map { ($0, record($0, date: 1)) })))
    }

    var listings: Int { state.withLock { $0.listings } }

    func delete(_ id: String) {
        state.withLock { state in Self.delete(id, in: &state) }
    }

    func add(_ id: String) {
        state.withLock { state in Self.add(id, in: &state) }
    }

    private static func add(_ id: String, in state: inout State) {
        state.photos[id] = record(id, date: 2)
        state.revision += 1
        state.touched.append((state.revision, id))
    }

    private static func delete(_ id: String, in state: inout State) {
        state.photos[id] = nil
        state.revision += 1
        state.touched.append((state.revision, id))
    }

    func requireAccess() throws(SourceError) { }

    func assets() async throws(SourceError) -> [PhotoRecord] {
        state.withLock { state in
            state.listings += 1
            let listed = Array(state.photos.values)
            if let id = state.deletedAfterListing { Self.delete(id, in: &state) }
            if let id = state.addedAfterListing { Self.add(id, in: &state) }
            return listed
        }
    }

    func changePosition() async -> Data? {
        state.withLock { $0.keepsHistory ? Data("\($0.revision)".utf8) : nil }
    }

    func changes(since position: Data) async throws(SourceError) -> SourceChanges? {
        state.withLock { state in
            guard state.keepsHistory, let from = Int(String(decoding: position, as: UTF8.self)) else { return nil }
            let named = Set(state.touched.filter { $0.revision > from }.map(\.id)).subtracting(state.forgotten)
            return SourceChanges(named: named, current: Array(state.photos.values), total: state.photos.count, position: Data("\(state.revision)".utf8))
        }
    }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }
}

/// A pass reads a source's history of changes when it keeps one, and lists everything when that cannot be trusted.
struct ChangeHistoryTests {
    let store = InMemoryIndexStore()

    func pass(_ source: HistorySource) async throws -> SyncSummary? {
        try await Indexer(store: store, embedding: ColorBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
            .update(sources: [source]).sync[source.id]
    }

    func held() throws -> Set<String> { try store.photoIDs(source: "memory") }

    @Test func aLaterPassReadsOnlyWhatChanged() async throws {
        let source = HistorySource(["a", "b", "c"])
        _ = try await pass(source)
        source.add("d")
        source.delete("b")

        #expect(try await pass(source) == SyncSummary(inserted: 1, updated: 0, deleted: 1, total: 3))
        #expect(source.listings == 1)
        #expect(try held() == ["a", "c", "d"])
    }

    /// A deletion and an addition during the listing keep the count, so only the position asked first tells of them.
    @Test func changesWhileTheListingRunsAreToldByTheNextPass() async throws {
        let source = HistorySource(["a", "b", "c"])
        source.state.withLock { $0.deletedAfterListing = "b"; $0.addedAfterListing = "e" }
        _ = try await pass(source)
        #expect(try held() == ["a", "b", "c"])
        source.state.withLock { $0.deletedAfterListing = nil; $0.addedAfterListing = nil }

        _ = try await pass(source)
        #expect(try held() == ["a", "c", "e"])
        #expect(source.listings == 1)
    }

    @Test func aHistoryThatLeavesADeletionOutIsNotTrusted() async throws {
        let source = HistorySource(["a", "b", "c"])
        _ = try await pass(source)
        source.state.withLock { $0.forgotten = ["b"] }
        source.delete("b")

        #expect(try await pass(source) == SyncSummary(inserted: 0, updated: 0, deleted: 1, total: 2))
        #expect(source.listings == 2)
        #expect(try held() == ["a", "c"])
    }

    @Test func aSourceWithoutAHistoryIsListedEveryPass() async throws {
        let source = HistorySource(["a", "b"])
        source.state.withLock { $0.keepsHistory = false }
        _ = try await pass(source)
        source.delete("b")

        _ = try await pass(source)
        #expect(source.listings == 2)
        #expect(try held() == ["a"])
        #expect(try store.changePosition(source: "memory") == nil)
    }
}
