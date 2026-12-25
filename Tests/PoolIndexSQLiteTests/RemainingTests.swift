import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
import PoolSearch
import Testing

@Suite struct RemainingTests {
    let store: PhotoStore

    init() throws {
        store = try PhotoStore(url: temporaryURL("remaining"), signature: "test")
    }

    @Test func aPhotoWithAVectorAndAFailureIsCountedOnceSoAPendingOneStillCounts() throws {
        _ = try store.sync([record("a"), record("b"), record("c")], source: "a")
        let rows = try store.rowIDs()
        let a = try #require(rows["a"]), c = try #require(rows["c"])
        try store.saveEmbeddings([(a, [1, 0])], failures: [])
        try store.markUnavailable(a)
        try store.saveEmbeddings([], failures: [(c, "embedding failed")])
        // b alone is pending; counting a twice would read as nothing left.
        #expect(try store.remaining() == 1)
        #expect(try store.pendingEmbeddings(after: nil, limit: 10).map(\.rowID) == [try #require(rows["b"])])
    }

    @Test func progressCountsAPhotoWithAVectorAndAFailureOnceSoAPendingOneStillCounts() throws {
        _ = try store.sync([record("a"), record("b")], source: "a")
        let a = try #require(try store.rowIDs()["a"])
        try store.saveEmbeddings([(a, [1, 0])], failures: [])
        try store.markUnavailable(a)
        let progress = try store.progress()
        #expect(progress.embedded == 1 && progress.failed == 0)
        #expect(!progress.isComplete)
    }

    @Test func aFullyIndexedLibraryHasNothingLeft() throws {
        _ = try store.sync([record("a"), record("b")], source: "a")
        try store.saveEmbeddings(try store.rowIDs().values.map { ($0, [1, 0]) }, failures: [])
        #expect(try store.remaining() == 0)
        #expect(try store.pendingEmbeddings(after: nil, limit: 1).isEmpty)
    }
}
