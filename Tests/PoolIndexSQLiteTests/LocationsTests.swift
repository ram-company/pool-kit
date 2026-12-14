import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
import PoolSearch
import PoolSources
import Testing

/// Where and when the library's located photos were taken, read without their vectors.
@Suite struct LocationsTests {
    let store: PhotoStore
    static let tbilisi = Coordinate(latitude: 41.69, longitude: 44.80)
    static let batumi = Coordinate(latitude: 41.65, longitude: 41.64)

    init() throws {
        store = try PhotoStore(url: temporaryURL("locations"), signature: "test")
        func photo(_ id: String, at seconds: Double?, _ location: Coordinate?, favorite: Bool = false) -> PhotoRecord {
            var photo = record(id, date: seconds.map(Date.init(timeIntervalSince1970:)))
            (photo.location, photo.isFavorite) = (location, favorite)
            return photo
        }
        _ = try store.sync(
            [
                photo("old", at: 100, Self.tbilisi), photo("new", at: 300, Self.batumi, favorite: true), photo("mid", at: 200, Self.tbilisi),
                photo("nowhere", at: 250, nil), photo("undated", at: nil, Self.batumi),
            ], source: "a")
    }

    @Test func everyLocatedPhotoComesNewestFirstWithNoVectorInTheIndex() throws {
        let located = try store.locations(PhotoQuery())
        #expect(located.map(\.id) == ["new", "mid", "old", "undated"])
        #expect(located.first == PhotoLocation(id: "new", source: "a", coordinate: Self.batumi, date: Date(timeIntervalSince1970: 300)))
        #expect(located.last?.date == nil)
        #expect(try store.progress().embedded == 0)
    }

    @Test func theQuerysFiltersNarrowIt() throws {
        var dates = PhotoQuery()
        (dates.from, dates.to) = (Date(timeIntervalSince1970: 150), Date(timeIntervalSince1970: 300))
        #expect(try store.locations(dates).map(\.id) == ["mid"])
        var favourites = PhotoQuery()
        favourites.favoritesOnly = true
        #expect(try store.locations(favourites).map(\.id) == ["new"])
        var near = PhotoQuery()
        near.areas = [Area(shape: .circle(center: Self.tbilisi, radius: 5_000))]
        #expect(try store.locations(near).map(\.id) == ["mid", "old"])
    }
}
