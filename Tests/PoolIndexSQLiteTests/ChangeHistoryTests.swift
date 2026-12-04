import Foundation
import GRDB
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
import PoolSources
import Testing

/// A source's saved position moves only in the commit of the listing or the changes it covers.
struct ChangeHistoryTests {
    let url = temporaryURL("history")
    let store: PhotoStore
    let first = Data("first".utf8), second = Data("second".utf8)

    init() throws {
        store = try PhotoStore(url: url, signature: "test")
    }

    /// What a stop between the photos' write and the position's does to the position's.
    private func stopBeforeThePositionIsSaved() throws {
        try DatabaseQueue(path: url.path).write { db in
            try db.execute(sql: """
                CREATE TRIGGER stop_saving BEFORE INSERT ON source_position BEGIN SELECT RAISE(ABORT, 'stopped'); END;
                CREATE TRIGGER stop_forgetting BEFORE DELETE ON source_position BEGIN SELECT RAISE(ABORT, 'stopped'); END;
                """)
        }
    }

    private func goOn() throws {
        try DatabaseQueue(path: url.path).write { try $0.execute(sql: "DROP TRIGGER stop_saving; DROP TRIGGER stop_forgetting") }
    }

    private func later(_ id: String) -> PhotoRecord {
        record(id, date: Date(timeIntervalSince1970: 2_000))
    }

    @Test func changesAndThePositionTheyEndAtCommitTogether() throws {
        _ = try store.sync([record("a"), record("b"), record("c")], source: "a", position: first)
        let changes = SourceChanges(changed: [record("d")], removed: ["c"], total: 3, position: second)

        try stopBeforeThePositionIsSaved()
        #expect(throws: IndexError.self) { try store.apply(changes, source: "a") }
        #expect(try store.photoIDs(source: "a") == ["a", "b", "c"])
        #expect(try store.changePosition(source: "a") == first)

        try goOn()
        #expect(try store.apply(changes, source: "a") == SyncSummary(inserted: 1, updated: 0, deleted: 1, total: 3))
        #expect(try store.photoIDs(source: "a") == ["a", "b", "d"])
        #expect(try store.changePosition(source: "a") == second)
    }

    @Test func aListingAndThePositionItWasTakenAtCommitTogether() throws {
        _ = try store.sync([record("a"), record("b")], source: "a", position: first)

        try stopBeforeThePositionIsSaved()
        #expect(throws: IndexError.self) { try store.sync([record("a")], source: "a", position: second) }
        #expect(throws: IndexError.self) { try store.sync([record("a")], source: "a", position: nil) }
        #expect(try store.photoIDs(source: "a") == ["a", "b"])
        #expect(try store.changePosition(source: "a") == first)

        try goOn()
        #expect(try store.sync([record("a")], source: "a", position: second).deleted == 1)
        #expect(try store.changePosition(source: "a") == second)
    }

    @Test func changesToldTwiceAreWrittenOnce() throws {
        _ = try store.sync([record("a"), record("b"), record("c")], source: "a", position: first)
        let changes = SourceChanges(changed: [record("d"), later("a")], removed: ["c", "never-held"], total: 3, position: second)
        #expect(try store.apply(changes, source: "a") == SyncSummary(inserted: 1, updated: 1, deleted: 1, total: 3))
        #expect(try store.apply(changes, source: "a") == SyncSummary(inserted: 0, updated: 0, deleted: 0, total: 3))
        #expect(try store.photoIDs(source: "a") == ["a", "b", "d"])
    }

    @Test func aHistoryThatLeavesADeletionOutWritesNothing() throws {
        _ = try store.sync([record("a"), record("b"), record("c")], source: "a", position: first)
        // The source lists two photos now, and its history names no photo that left.
        let changes = SourceChanges(changed: [later("a")], removed: [], total: 2, position: second)
        #expect(try store.apply(changes, source: "a") == nil)
        #expect(try store.photoIDs(source: "a") == ["a", "b", "c"])
        #expect(try store.records(ids: ["a"]).first?.modificationDate == Date(timeIntervalSince1970: 1_000))
        #expect(try store.changePosition(source: "a") == first)
    }

    @Test func aChangedPhotoKeepsItsVectorUnlessItsPixelsChanged() throws {
        _ = try store.sync([record("a"), record("b")], source: "a", position: first)
        let rows = try store.rowIDs()
        try store.saveEmbeddings([(try #require(rows["a"]), [1, 0]), (try #require(rows["b"]), [0, 1])], failures: [])
        var favourite = later("a"), edited = later("b")
        favourite.isFavorite = true
        edited.contentSignature = "2"

        let changes = SourceChanges(changed: [favourite, edited], removed: [], total: 2, position: second)
        #expect(try store.apply(changes, source: "a") == SyncSummary(inserted: 0, updated: 2, deleted: 0, total: 2))
        #expect(try store.pendingEmbeddings(after: nil, limit: 10).map(\.record.id) == ["b"])
        #expect(try store.records(ids: ["a"]).first?.isFavorite == true)
    }

    @Test func onlyTheSourcesOwnPhotosCountAndChange() throws {
        _ = try store.sync([record("a"), record("b")], source: "a", position: first)
        _ = try store.sync([record("x", source: "b")], source: "b", position: nil)
        // "x" is another source's: the history can neither remove it nor take it over.
        let changes = SourceChanges(changed: [record("x")], removed: ["x"], total: 2, position: second)
        #expect(try store.apply(changes, source: "a") == SyncSummary(inserted: 0, updated: 0, deleted: 0, total: 2))
        #expect(try store.photoIDs(source: "b") == ["x"])
    }

    /// Ids are unique across the index, so a listing can only remove its own source's photos, empty or not.
    @Test func aListingNeverRemovesAnotherSourcesPhotos() throws {
        _ = try store.sync([record("x", source: "b"), record("y", source: "b")], source: "b", position: nil)
        _ = try store.sync([record("a"), record("x")], source: "a", position: nil)
        #expect(try store.sync([], source: "a", position: nil).deleted == 1)
        #expect(try store.photoIDs(source: "b") == ["x", "y"])
        #expect(try store.photoIDs(source: "a").isEmpty)
    }

    @Test func aListingWithoutAPositionAndARemovedSourceForgetTheSavedOne() throws {
        _ = try store.sync([record("a")], source: "a", position: first)
        _ = try store.sync([record("a")], source: "a")
        #expect(try store.changePosition(source: "a") == nil)

        _ = try store.sync([record("a")], source: "a", position: first)
        _ = try store.removeSource("a")
        #expect(try store.changePosition(source: "a") == nil)
    }

    @Test func anIndexWrittenBeforePositionsHasNoneSaved() throws {
        let fixture = try #require(Bundle.module.url(forResource: "index-before-move", withExtension: "sqlite"))
        let old = temporaryURL("old-history")
        try FileManager.default.copyItem(at: fixture, to: old)
        let store = try PhotoStore(url: old, signature: "siglip2-test")
        #expect(try store.changePosition(source: "a") == nil)
        #expect(try store.sync(try store.records(ids: ["beach"]), source: "a", position: first).deleted == 3)
        #expect(try store.changePosition(source: "a") == first)
    }
}
