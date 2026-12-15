import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Testing

/// A model whose files are not there: it is made, and cannot load.
private struct MissingModel: EmbeddingBackend {
    var imageSide: CGFloat { 64 }
    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { throw .loadFailed("no model") }
    func embed(text: String) async throws(ModelError) -> [Float] { throw .loadFailed("no model") }
}

/// `locations(in:)` gives where and when the library's photos were taken, with no vector and no model.
@Suite(.timeLimit(.minutes(1))) struct LocationsTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-locations-\(UUID().uuidString)")
    static let home = Coordinate(latitude: 41.69, longitude: 44.80)
    /// Inside the box around a 5 km circle at `home`, outside the circle itself.
    static let corner = Coordinate(latitude: 41.69 + 0.043, longitude: 44.80 + 0.058)
    static let away = Coordinate(latitude: 48.85, longitude: 2.35)

    /// `p4` down to `p1`, taken on day 4 down to day 1: at home, in the box's corner, far away, and with no location.
    private func library() throws -> SharingSource {
        let places: [(String, Coordinate?)] = [("p4", Self.home), ("p3", Self.corner), ("p2", Self.away), ("p1", nil)]
        let records = places.enumerated().map { index, place in
            PhotoRecord(
                id: place.0, source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(4 - index) * 86_400),
                modificationDate: nil, location: place.1, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12,
                duration: .zero)
        }
        let image = try #require(Colours.image((1, 0, 0)))
        return SharingSource(records: records, images: Dictionary(uniqueKeysWithValues: records.map { ($0.id, image) }))
    }

    private func photos(_ library: SharingSource, embedding: @escaping @Sendable () throws(ModelError) -> any EmbeddingBackend<ModelError> = { ColorBackend() }) -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ throws(ModelError) in try embedding() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.resumesUnfinishedWork = false
        return PhotoIndex(config: config)
    }

    @Test func everyLocatedPhotoComesInOneCallNewestFirst() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = photos(try library())
        #expect(try await photos.locations().isEmpty)
        try await photos.index()
        let located = try await photos.locations()
        #expect(located.map(\.id) == ["p4", "p3", "p2"])
        #expect(located.first == PhotoLocation(id: "p4", source: "photos", coordinate: Self.home, date: Date(timeIntervalSince1970: 4 * 86_400)))
    }

    @Test func aRegionIsTestedExactlyAndDatesNarrowIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = photos(try library())
        try await photos.index()
        var near = PhotoQuery()
        near.areas = [Area(shape: .circle(center: Self.home, radius: 5_000))]
        // The corner of the circle's box is outside the circle.
        #expect(try await photos.locations(in: near).map(\.id) == ["p4"])
        var early = PhotoQuery()
        early.to = Date(timeIntervalSince1970: 3.5 * 86_400)
        #expect(try await photos.locations(in: early).map(\.id) == ["p3", "p2"])
    }

    @Test func theyAreThereBeforeAnyVectorAndOnlyForPhotosThePersonShares() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        // The library is listed, and the model cannot load: nothing is embedded.
        let broken = photos(library) { MissingModel() }
        await #expect(throws: PhotoIndexError.self) { try await broken.index() }
        #expect(try await broken.progress().embedded == 0)
        #expect(try await broken.locations().map(\.id) == ["p4", "p3", "p2"])

        // An index whose model cannot even be made answers too: the call makes none.
        let modelless = photos(library) { () throws(ModelError) in throw .loadFailed("no such model") }
        #expect(try await modelless.locations().map(\.id) == ["p4", "p3", "p2"])

        library.share(.only(["p4", "p1"]))
        #expect(try await broken.locations().map(\.id) == ["p4"])
    }

    @Test func aPhotoOfAnotherSourceIsNotTakenForOneThePersonStoppedSharing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = photos(library)
        try await photos.index()
        // The directory also holds a located photo of a source the app used before.
        let other = PhotoRecord(
            id: "/old/folder/a.jpg", source: "folder:/old/folder", contentSignature: "1", creationDate: Date(timeIntervalSince1970: 0),
            modificationDate: nil, location: Self.away, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12,
            duration: .zero)
        _ = try photos.config.openIndex(photos.config.model.signature, photos.config.people, .writing).sync([other], source: other.source)
        library.share(.only(["p4"]))
        #expect(try await photos.locations().map(\.id) == ["p4", "/old/folder/a.jpg"])
    }

    @Test func datesOutOfOrderAreRefusedAsForASearch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var crossed = PhotoQuery()
        (crossed.from, crossed.to) = (Date(timeIntervalSince1970: 2), Date(timeIntervalSince1970: 1))
        let refused = await #expect(throws: PhotoIndexError.self) { try await photos(try library()).locations(in: crossed) }
        #expect(refused?.code == PhotoIndexError.search(.invalidQuery(.fromNotBeforeTo)).code)
    }
}
