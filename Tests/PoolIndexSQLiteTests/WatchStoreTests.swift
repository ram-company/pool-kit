import Foundation
import GRDB
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
@_spi(PoolCLI) import PoolSearch
import PoolSources
import Testing

@Suite struct WatchStoreTests {
    let url = temporaryURL("watches")
    let store: PhotoStore

    init() throws {
        store = try PhotoStore(url: url, signature: "test")
    }

    private func rows(_ ids: [String]) throws -> [String: Int64] {
        _ = try store.sync(ids.map { record($0) }, source: "a")
        return Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 100).map { ($0.record.id, $0.rowID) })
    }

    private func watch(_ id: String, text: String = "a dog", since: Date = Date(timeIntervalSince1970: 0)) -> Watch {
        Watch(id: id, text: text, sensitivity: .standard, since: since)
    }

    @Test func aVectorMarksItsPhotoAsAwaitingWatchesOnlyOnceAWatchIsStored() throws {
        let rows = try rows(["a", "b"])
        try store.saveEmbeddings([(try #require(rows["a"]), [1, 0])], failures: [])
        #expect(try store.photosAwaitingWatches(limit: 10, vectors: true).isEmpty)
        try store.saveWatches([watch("dogs")])
        try store.saveEmbeddings([(try #require(rows["b"]), [0, 1])], failures: [])
        let awaiting = try store.photosAwaitingWatches(limit: 10, vectors: true)
        #expect(awaiting.map(\.record.id) == ["b"])
        #expect(awaiting.first?.vector == [0, 1])
        #expect(try store.photosAwaitingWatches(limit: 10, vectors: false).map { $0.vector == nil } == [true])
    }

    @Test func aPhotoIsFirstStoredWhenALaterListingOrAChangeBringsItButNotByAFirstListingOrACatchUp() throws {
        try store.saveWatches([watch("dogs")])
        _ = try store.sync([record("first")], source: "a", position: nil)
        _ = try store.sync([record("first"), record("later")], source: "a", position: nil)
        _ = try store.sync([record("first"), record("later"), record("caught-up")], source: "a", position: Data([1]))
        _ = try store.apply(SourceChanges(changed: [record("changed")], removed: [], total: 4, position: Data([2])), source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 10).map { ($0.record.id, $0.rowID) })
        try store.saveEmbeddings(try rows.values.sorted().map { ($0, [1, 0]) }, failures: [])
        let stored = Dictionary(uniqueKeysWithValues: try store.photosAwaitingWatches(limit: 10, vectors: true).map { ($0.record.id, $0.firstStored != nil) })
        #expect(stored == ["first": false, "later": true, "caught-up": false, "changed": true])
    }

    @Test func aListingAfterAnEmptyOneIsNotTheSourcesFirst() throws {
        try store.saveWatches([watch("dogs")])
        _ = try store.sync([], source: "a", position: nil)
        _ = try store.sync([record("saved-after")], source: "a", position: nil)
        let row = try #require(try store.pendingText(PhotoQuery(), after: 0, limit: 10).first?.rowID)
        try store.saveEmbeddings([(row, [1, 0])], failures: [])
        #expect(try store.photosAwaitingWatches(limit: 10, vectors: true).map { $0.firstStored != nil } == [true])
    }

    @Test func matchesAndTheEndOfWaitingCommitTogetherAndAPhotoIsInAWatchsInboxOnce() throws {
        let rows = try rows(["a", "b"])
        try store.saveWatches([watch("dogs"), watch("cats", text: "a cat")])
        let a = try #require(rows["a"]), b = try #require(rows["b"])
        try store.saveEmbeddings([(a, [1, 0]), (b, [0, 1])], failures: [])
        let found = Date(timeIntervalSince1970: 100)
        try store.saveWatchMatches([(id: "m1", watch: "dogs", rowID: a, score: 0.2)], evaluated: [a, b], foundAt: found, keeping: 10)
        #expect(try store.photosAwaitingWatches(limit: 10, vectors: true).isEmpty)
        // An edit embeds the photo again: it waits again, and the same photo is not added to the same inbox twice.
        try store.saveEmbeddings([(a, [1, 0])], failures: [])
        #expect(try store.photosAwaitingWatches(limit: 10, vectors: true).map(\.rowID) == [a])
        try store.saveWatchMatches(
            [(id: "m2", watch: "dogs", rowID: a, score: 0.3), (id: "m3", watch: "cats", rowID: a, score: 0.1)], evaluated: [a], foundAt: found,
            keeping: 10)
        let dogs = try store.watchMatches("dogs", unreadOnly: false)
        #expect(dogs.map(\.id) == ["m1"] && dogs.first?.photo.id == "a" && dogs.first?.score == 0.2 && dogs.first?.foundAt == found)
        #expect(try store.watchMatches("cats", unreadOnly: false).map(\.id) == ["m3"])
    }

    @Test func aPhotoRemovedMeanwhileDoesNotLoseTheOthersMatches() throws {
        let rows = try rows(["gone", "kept"])
        try store.saveWatches([watch("dogs")])
        let gone = try #require(rows["gone"]), kept = try #require(rows["kept"])
        try store.saveEmbeddings([(gone, [1, 0]), (kept, [1, 0])], failures: [])
        _ = try store.keepOnly(["kept"], source: "a")
        try store.saveWatchMatches(
            [(id: "m1", watch: "dogs", rowID: gone, score: 0.2), (id: "m2", watch: "dogs", rowID: kept, score: 0.2)], evaluated: [gone, kept],
            foundAt: Date(timeIntervalSince1970: 1), keeping: 10)
        #expect(try store.watchMatches("dogs", unreadOnly: false).map(\.id) == ["m2"])
        #expect(try store.photosAwaitingWatches(limit: 10, vectors: false).isEmpty)
    }

    @Test func anInboxKeepsItsNewestMatchesAndLosesAPhotoThatLeavesTheIndex() throws {
        let rows = try rows(["a", "b", "c"])
        try store.saveWatches([watch("dogs")])
        let ids = try ["a", "b", "c"].map { try #require(rows[$0]) }
        for (n, row) in ids.enumerated() {
            try store.saveWatchMatches(
                [(id: "m\(n)", watch: "dogs", rowID: row, score: 0.2)], evaluated: [row], foundAt: Date(timeIntervalSince1970: Double(n)), keeping: 2)
        }
        #expect(try store.watchMatches("dogs", unreadOnly: false).map(\.id) == ["m2", "m1"])
        _ = try store.keepOnly(["a", "c"], source: "a")
        #expect(try store.watchMatches("dogs", unreadOnly: false).map(\.id) == ["m2"])
    }

    @Test func aReadMatchLeavesTheUnreadAndARemovedWatchTakesItsInbox() throws {
        let rows = try rows(["a", "b"])
        try store.saveWatches([watch("dogs")])
        let a = try #require(rows["a"]), b = try #require(rows["b"])
        try store.saveWatchMatches(
            [(id: "m1", watch: "dogs", rowID: a, score: 0.2), (id: "m2", watch: "dogs", rowID: b, score: 0.2)], evaluated: [a, b],
            foundAt: Date(timeIntervalSince1970: 1), keeping: 10)
        try store.markWatchMatchesRead(["m1"])
        #expect(try store.watchMatches("dogs", unreadOnly: true).map(\.id) == ["m2"])
        try store.removeWatch("dogs")
        #expect(try store.watches().isEmpty)
        #expect(try store.watchMatches("dogs", unreadOnly: false).isEmpty)
    }

    @Test func savingAStoredWatchAgainChangesItsTextAndKeepsItsStartAndInbox() throws {
        let rows = try rows(["a"])
        let a = try #require(rows["a"])
        try store.saveWatches([watch("dogs", since: Date(timeIntervalSince1970: 10))])
        try store.saveWatchMatches([(id: "m1", watch: "dogs", rowID: a, score: 0.2)], evaluated: [a], foundAt: Date(), keeping: 10)
        var changed = watch("dogs", text: "a puppy", since: Date(timeIntervalSince1970: 99))
        changed.sensitivity = .loose
        try store.saveWatches([changed])
        #expect(try store.watches() == [Watch(id: "dogs", text: "a puppy", sensitivity: .loose, since: Date(timeIntervalSince1970: 10))])
        #expect(try store.watchMatches("dogs", unreadOnly: false).map(\.id) == ["m1"])
    }

    /// The index keeps a watch's sensitivity as a kind and a score, not as Swift's encoding of the enum.
    @Test func aSensitivityIsStoredAsAKindAndAMinimumScore() throws {
        let sensitivities: [WatchSensitivity] = [.strict, .standard, .loose, .minimumScore(0.21)]
        try store.saveWatches(sensitivities.enumerated().map { n, sensitivity in
            Watch(id: "w\(n)", text: "a dog", sensitivity: sensitivity, since: Date(timeIntervalSince1970: 0))
        })
        #expect(try store.watches().map(\.sensitivity) == sensitivities)
        let rows = try DatabaseQueue(path: url.path).read { db in try Row.fetchAll(db, sql: "SELECT kind, minimumScore FROM watch ORDER BY id") }
        let kinds: [String] = rows.map { $0["kind"] }
        let scores: [Double?] = rows.map { $0["minimumScore"] }
        #expect(kinds == ["strict", "standard", "loose", "minimum_score"])
        #expect(scores == [nil, nil, nil, 0.21])
    }

    /// An index whose watches were stored in the first form keeps them, with their inbox.
    @Test func watchesStoredBeforeTheColumnsAreReadAfterTheMigration() throws {
        let url = temporaryURL("watches-v17")
        let queue = try DatabaseQueue(path: url.path)
        try PhotoStore.migrator.migrate(queue, upTo: "v17 watches")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO watch (id, text, sensitivity, since) VALUES
                    ('dogs', 'a dog', '{"loose":{}}', 10), ('cats', 'a cat', '{"minimumScore":{"_0":0.2}}', 20)
                """)
            try db.execute(sql: "INSERT INTO photo (localIdentifier, source, contentSignature, kind, isScreenshot, isFavorite, pixelWidth, pixelHeight, duration) VALUES ('a', 'a', '1', 'photo', 0, 0, 10, 10, 0)")
            try db.execute(sql: "INSERT INTO watch_match (id, watch, photoID, score, foundAt) VALUES ('m1', 'dogs', 1, 0.3, 30)")
        }
        try queue.close()
        let store = try PhotoStore(url: url, signature: "test")
        #expect(try store.watches() == [
            Watch(id: "cats", text: "a cat", sensitivity: .minimumScore(0.2), since: Date(timeIntervalSince1970: 20)),
            Watch(id: "dogs", text: "a dog", sensitivity: .loose, since: Date(timeIntervalSince1970: 10)),
        ])
        #expect(try store.watchMatches("dogs", unreadOnly: false).map(\.id) == ["m1"])
    }
}
