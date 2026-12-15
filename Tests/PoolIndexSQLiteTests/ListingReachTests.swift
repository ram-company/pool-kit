import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
@_spi(PoolCLI) import PoolPeopleTesting
@_spi(PoolCLI) import PoolPlacesTesting
import PoolSearch
import PoolSources
import Testing

/// What the index holds of a first listing that hands its photos over before it ends, and which photos a pass takes first.
@Suite struct ListingReachTests {
    let url = temporaryURL("reach")
    let store: PhotoStore

    init() throws {
        store = try PhotoStore(url: url, signature: "test")
    }

    static func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    @Test func photosHandedOverEarlyAreSettledAndNothingIsRemoved() throws {
        _ = try store.addListed([record("kept", date: Self.at(3)), record("edited", date: Self.at(2))], source: "a", reach: nil)
        let rows = try store.rowIDs()
        try store.saveEmbeddings([(try #require(rows["kept"]), [1, 0]), (try #require(rows["edited"]), [0, 1])], failures: [])

        var edited = record("edited", date: Self.at(2))
        edited.contentSignature = "2"
        // The run names neither `kept` nor anything gone: both stay, and only the edited photo loses its vector.
        let summary = try store.addListed([edited, record("new", date: Self.at(1))], source: "a", reach: nil)
        #expect(summary == ListedSummary(inserted: 1, updated: 1, repixeled: [try #require(rows["edited"]): "2"]))
        #expect(try store.photoIDs(source: "a") == ["kept", "edited", "new"])
        #expect(try store.vector(for: "kept") != nil)
        #expect(try store.vector(for: "edited") == nil)
        #expect(try store.pendingEmbeddings(after: nil, limit: 10).map(\.record.id) == ["edited", "new"])
    }

    @Test func whatALaneMadeForAPhotoTheListingRemovedIsDropped() throws {
        _ = try store.addListed([record("kept"), record("gone")], source: "a", reach: nil)
        let rows = try store.rowIDs()
        let (kept, gone) = (try #require(rows["kept"]), try #require(rows["gone"]))
        try store.saveWatches([Watch(id: "w", text: "anything", sensitivity: .standard, since: .distantPast)])
        // The whole listing no longer names `gone`, while a lane still holds its picture.
        _ = try store.sync([record("kept")], source: "a")
        try store.saveEmbeddings([(kept, [1, 0]), (gone, [0, 1])], failures: [(gone, "embedding failed")])
        try store.markUnavailable(gone)
        #expect(try store.progress() == IndexProgress(total: 1, embedded: 1, failed: 0, located: 0))
        #expect(try store.photosAwaitingWatches(limit: 10, vectors: true).map(\.record.id) == ["kept"])
    }

    @Test func theReachIsKeptAcrossOpeningsUntilAWholeListingIsSaved() throws {
        #expect(try store.listingReach(source: "a") == .none)
        let open = ListingReach.Open(after: Self.at(2), expected: 5)
        _ = try store.addListed([record("3", date: Self.at(3)), record("2", date: Self.at(2))], source: "a", reach: open)
        #expect(try store.listingReach(source: "a") == .open(open))
        // The library's count from the first run on, and never complete while photos are still to come.
        #expect(try store.progress().total == 5)
        try store.saveEmbeddings(try store.rowIDs().values.map { ($0, [1, 0]) }, failures: [])
        #expect(try store.progress() == IndexProgress(total: 5, embedded: 2, failed: 0, located: 0))
        #expect(try !store.progress().isComplete)
        #expect(try store.remaining() == 0)

        let reopened = try PhotoStore(url: url, signature: "test")
        #expect(try reopened.listingReach(source: "a") == .open(open))
        let reader = try PhotoStore(
            url: url, signature: "test", people: InMemoryPeopleStore(), countries: FixedPlaceLookup([]), categoryNames: [], creatorSource: "photos",
            readOnly: true)
        #expect(try reader.progress().total == 5)

        _ = try store.sync([record("3", date: Self.at(3)), record("2", date: Self.at(2)), record("1", date: Self.at(1))], source: "a")
        #expect(try store.listingReach(source: "a") == .whole)
        #expect(try store.progress().total == 3)
        // A whole listing stays whole: a later run handed over early leaves no reach behind.
        _ = try store.addListed([record("0", date: Self.at(0))], source: "a", reach: open)
        #expect(try store.listingReach(source: "a") == .whole)
        #expect(try store.progress().total == 4)
    }

    @Test func aListingThatCannotCountAheadOrGrewIsStillNotComplete() throws {
        _ = try store.addListed([record("1")], source: "a", reach: ListingReach.Open(after: nil, expected: nil))
        _ = try store.addListed([record("2", source: "b"), record("3", source: "b")], source: "b", reach: ListingReach.Open(after: nil, expected: 1))
        try store.saveEmbeddings(try store.rowIDs().values.map { ($0, [1, 0]) }, failures: [])
        let progress = try store.progress()
        #expect((progress.total, progress.embedded, progress.isComplete) == (5, 3, false))
    }

    @Test func aReachCoversTheDatesItsListingHasPassed() {
        #expect(!ListingReach.none.covers(from: .distantPast))
        #expect(ListingReach.whole.covers(from: .distantPast))
        let open = ListingReach.open(ListingReach.Open(after: Self.at(10), expected: nil))
        #expect(open.covers(from: Self.at(11)))
        // Photos taken at the very moment the listing stands at may still be to come.
        #expect(!open.covers(from: Self.at(10)))
        #expect(!ListingReach.open(ListingReach.Open(after: nil, expected: 3)).covers(from: .distantFuture))
    }

    @Test func removingASourceForgetsItsReach() throws {
        try store.addSource("a")
        _ = try store.addListed([record("1")], source: "a", reach: ListingReach.Open(after: nil, expected: 9))
        _ = try store.removeSource("a")
        #expect(try store.listingReach(source: "a") == .none)
        #expect(try store.progress().total == 0)
    }

    @Test func thePhotosAskedForFirstArePendingOnesTheQueryLeavesIn() throws {
        var favourite = record("favourite", date: Self.at(1))
        favourite.isFavorite = true
        var video = record("video", date: Self.at(5))
        video.kind = .video
        _ = try store.sync(
            [record("4", date: Self.at(4)), record("3", date: Self.at(3)), record("2", date: Self.at(2)), favourite, video, record("other", source: "b", date: Self.at(3))],
            source: "a")
        _ = try store.sync([record("other", source: "b", date: Self.at(3))], source: "b")
        try store.saveEmbeddings([(try #require(try store.rowIDs()["3"]), [1, 0])], failures: [])

        var dates = PhotoQuery()
        (dates.from, dates.to) = (Self.at(2), Self.at(5))
        // Newest first, without the photo that has its vector and without the other source's.
        #expect(try store.pendingEmbeddings(matching: dates, from: ["a"], after: nil, limit: 10).map(\.record.id) == ["4", "2"])
        let first = try store.pendingEmbeddings(matching: dates, from: ["a"], after: nil, limit: 1)
        #expect(try store.pendingEmbeddings(matching: dates, from: ["a"], after: first.last?.cursor, limit: 10).map(\.record.id) == ["2"])

        var favourites = PhotoQuery()
        favourites.favoritesOnly = true
        #expect(try store.pendingEmbeddings(matching: favourites, from: nil, after: nil, limit: 10).map(\.record.id) == ["favourite"])
        var videos = PhotoQuery()
        videos.kinds = [.video]
        #expect(try store.pendingEmbeddings(matching: videos, from: nil, after: nil, limit: 10).map(\.record.id) == ["video"])
    }
}
