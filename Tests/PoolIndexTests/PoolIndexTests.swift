import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategories
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexTesting
import PoolSearch
import PoolSources
import Testing

func record(_ id: String, source: String = "a", date: Double? = 1_000, kind: PhotoQuery.Kind = .photo, location: Coordinate? = nil) -> PhotoRecord {
    PhotoRecord(
        id: id, source: source, contentSignature: "1", creationDate: date.map(Date.init(timeIntervalSince1970:)),
        modificationDate: nil, location: location, kind: kind, isScreenshot: false, isFavorite: false,
        pixelWidth: 10, pixelHeight: 10, duration: .zero,
    )
}

struct EventTests {
    @Test func aLongGapOrABigMoveStartsANewEvent() {
        let tbilisi = Coordinate(latitude: 41.7151, longitude: 44.8271)
        let nearby = Coordinate(latitude: 41.7200, longitude: 44.8000)
        let batumi = Coordinate(latitude: 41.6168, longitude: 41.6367)
        let photos = [
            Events.Photo(rowID: 1, date: 0, location: tbilisi),
            Events.Photo(rowID: 2, date: 3600, location: nil),
            Events.Photo(rowID: 3, date: 7200, location: nearby),
            Events.Photo(rowID: 4, date: 7300, location: batumi),
            Events.Photo(rowID: 5, date: 7300 + 3 * 3600 + 1, location: batumi),
        ]
        let events = Events.group(photos)
        #expect([1, 2, 3, 4, 5].map { events[$0] } == [1, 1, 1, 4, 5])
    }
}

struct InMemoryIndexStoreTests {
    @Test func aSyncReportsWhatChangedAndKeepsOtherSources() throws {
        let store = InMemoryIndexStore(records: [record("b1", source: "b")])
        #expect(try store.sync([record("1"), record("2")], source: "a") == SyncSummary(inserted: 2, updated: 0, deleted: 0, total: 2))
        var moved = record("1")
        moved.isFavorite = true
        #expect(try store.sync([moved], source: "a") == SyncSummary(inserted: 0, updated: 1, deleted: 1, total: 1))
        #expect(store.photos.map(\.record.id) == ["b1", "1"])
    }

    @Test func pendingPhotosComeNewestFirstOnceEachAndLeaveWhenSaved() throws {
        let store = InMemoryIndexStore(records: [record("old", date: 1), record("new", date: 3), record("undated", date: nil), record("mid", date: 2)])
        let first = try store.pendingEmbeddings(after: nil, limit: 2)
        #expect(first.map(\.record.id) == ["new", "mid"])
        #expect(try store.pendingEmbeddings(after: first.last?.cursor, limit: 10).map(\.record.id) == ["old", "undated"])
        try store.saveEmbeddings([(first[0].rowID, [1, 0])], failures: [(first[1].rowID, "embedding failed")])
        try store.markUnavailable(try #require(store.photo(id: "old")).rowID)
        #expect(try store.pendingEmbeddings(after: nil, limit: 10).map(\.record.id) == ["undated"])
        #expect(try store.progress() == IndexProgress(total: 4, embedded: 1, failed: 2, located: 0))
        try store.clearFailures()
        #expect(try store.pendingEmbeddings(after: nil, limit: 10).count == 3)
    }

    @Test func eachJobSeesItsOwnPendingStillsAndKeepsWhatItWrites() throws {
        let store = InMemoryIndexStore(records: [record("1"), record("v", kind: .video), record("2", source: "b")])
        var onlyA = PhotoQuery()
        onlyA.sources = ["a"]
        let text = try store.pendingText(onlyA, after: 0, limit: 10)
        #expect(text.map(\.record.id) == ["1"])
        try store.saveText([(text[0].rowID, "menu")])
        #expect(try store.pendingText(PhotoQuery(), after: 0, limit: 10).map(\.record.id) == ["2"])
        #expect(store.photo(id: "1")?.text == .some("menu"))
        #expect(try store.pendingFrames(PhotoQuery(), after: nil, limit: 10).map(\.record.id) == ["v"])
        try store.saveCreators([(text[0].rowID, nil)], depth: 1)
        #expect(try store.pendingCreators(PhotoQuery(), depth: 1, after: 0, limit: 10).map(\.record.id) == ["2"])
        #expect(try store.pendingCreators(PhotoQuery(), depth: 2, after: 0, limit: 10).map(\.record.id) == ["1", "2"])
    }

    @Test func aPhotoThatMovesWaitsForItsPlaceAgain() throws {
        let tbilisi = Coordinate(latitude: 41.69, longitude: 44.80)
        let store = InMemoryIndexStore(records: [record("1", location: tbilisi)])
        let row = try #require(try store.unplacedPhotos().first).rowID
        try store.savePlaces([(row, nil)])
        #expect(try store.unplacedPhotos().isEmpty)
        _ = try store.sync([record("1", location: Coordinate(latitude: 41.64, longitude: 41.63))], source: "a")
        #expect(try store.unplacedPhotos().map(\.rowID) == [row])
    }

    @Test func aFailureSetOnTheStoreIsWhatEveryCallThrows() throws {
        let store = InMemoryIndexStore(records: [record("1")])
        store.fail(with: .newerIndex)
        #expect(throws: IndexError.newerIndex) { try store.progress() }
        store.fail(with: nil)
        #expect(try store.progress().total == 1)
    }

    @Test func aFixedReaderSaysWhatItWasGiven() async throws {
        let image = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        #expect(await FixedTextReader(text: "menu").text(in: image) == "menu")
        #expect(await FixedTextReader(text: nil).text(in: image) == nil)
    }
}

/// The store apps test against keeps to what the SQLite index does.
@Suite struct InMemoryWatchTests {
    @Test(arguments: [false, true]) func aPhotoThatLeavesTheIndexLeavesTheInboxes(byChange: Bool) throws {
        let store = InMemoryIndexStore()
        _ = try store.sync([record("gone"), record("kept")], source: "a")
        try store.saveWatches([Watch(id: "dogs", text: "a dog", sensitivity: .standard, since: Date(timeIntervalSince1970: 0))])
        for (id, photo) in [("m1", "gone"), ("m2", "kept")] {
            let row = try #require(store.photo(id: photo)?.rowID)
            try store.saveWatchMatches([(id: id, watch: "dogs", rowID: row, score: 1)], evaluated: [row], foundAt: Date(), keeping: 10)
        }
        if byChange {
            _ = try store.apply(SourceChanges(changed: [], removed: ["gone"], total: 1, position: Data()), source: "a")
        } else {
            _ = try store.sync([record("kept")], source: "a")
        }
        #expect(try store.watchMatches("dogs", unreadOnly: false).map(\.id) == ["m2"])
    }

    @Test func aPhotoRemovedMeanwhileDoesNotLoseTheOthersMatches() throws {
        let store = InMemoryIndexStore()
        _ = try store.sync([record("gone"), record("kept")], source: "a")
        try store.saveWatches([Watch(id: "dogs", text: "a dog", sensitivity: .standard, since: Date(timeIntervalSince1970: 0))])
        let gone = try #require(store.photo(id: "gone")?.rowID), kept = try #require(store.photo(id: "kept")?.rowID)
        _ = try store.keepOnly(["kept"], source: "a")
        try store.saveWatchMatches(
            [(id: "m1", watch: "dogs", rowID: gone, score: 1), (id: "m2", watch: "dogs", rowID: kept, score: 1)], evaluated: [gone, kept],
            foundAt: Date(), keeping: 10)
        #expect(try store.watchMatches("dogs", unreadOnly: false).map(\.id) == ["m2"])
    }
}
