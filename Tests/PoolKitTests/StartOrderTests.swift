import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import Synchronization
import Testing

/// A library that notes the order its photos' images are asked for in.
private final class OrderedLibrary: AssetSource {
    let id = "photos"
    let records: [PhotoRecord]
    let albumList: [PhotoAlbum]
    let image: CGImage
    let loaded = Mutex<[String]>([])

    init(records: [PhotoRecord], albums: [PhotoAlbum] = [], image: CGImage) {
        self.records = records
        albumList = albums
        self.image = image
    }

    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { records }
    func albums() async throws(SourceError) -> [PhotoAlbum] { albumList }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        loaded.withLock { $0.append(asset.id) }
        return image
    }
}

/// `index(startingWith:)` says where a pass starts, and never what it covers.
@Suite(.timeLimit(.minutes(1))) struct StartOrderTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-start-\(UUID().uuidString)")

    /// Photos `p6` down to `p1`, taken on day 6 down to day 1, `p2` and `p1` in the album "Trip".
    private func library() throws -> OrderedLibrary {
        let records = (1...6).reversed().map { day in
            PhotoRecord(
                id: "p\(day)", source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(day) * 86_400),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12,
                duration: .zero)
        }
        return OrderedLibrary(
            records: records, albums: [PhotoAlbum(id: "trip", title: "Trip", kind: .album, photoIDs: ["p2", "p1"])],
            image: try #require(Colours.image((1, 0, 0))))
    }

    private func photos(_ library: OrderedLibrary) -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.indexOptions.localWorkers = 1
        config.resumesUnfinishedWork = false
        return PhotoIndex(config: config)
    }

    @Test func aPassStartsWithThePhotosNamedAndIndexesEveryOther() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = photos(library)
        var days = PhotoQuery()
        (days.from, days.to) = (Date(timeIntervalSince1970: 2 * 86_400), Date(timeIntervalSince1970: 4 * 86_400))
        let summary = try await photos.index(startingWith: days)
        #expect(summary.embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p3", "p2", "p6", "p5", "p4", "p1"])
        // The order was the call's: the next pass starts with the newest again.
        #expect(photos.writer.startingWith == nil)
    }

    @Test func anAlbumCountsOnceItIsSaved() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        var trip = PhotoQuery()
        trip.albums = ["Trip"]
        // This library's listing is saved whole, albums included, before anything is embedded: the album counts from the first page.
        let summary = try await photos(library).index(startingWith: trip)
        #expect(summary.embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p2", "p1", "p6", "p5", "p4", "p3"])

    }

    @Test func aNameTheIndexDoesNotHoldStartsWithTheNewest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        var unknown = PhotoQuery()
        unknown.albums = ["No such album"]
        #expect(try await photos(library).index(startingWith: unknown).embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p6", "p5", "p4", "p3", "p2", "p1"])
    }

    @Test func aStartOrderThatCannotBeAnsweredIsRefusedBeforeAnyPass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = photos(library)
        var person = PhotoQuery()
        person.people = ["Nino"]
        let unsupported = await #expect(throws: PhotoIndexError.self) { try await photos.index(startingWith: person) }
        #expect(unsupported?.code == PhotoIndexError.notSupported("").code)
        var crossed = PhotoQuery()
        crossed.kinds = [.screenshot]
        crossed.excludeScreenshots = true
        let conflict = await #expect(throws: PhotoIndexError.self) { try await photos.index(startingWith: crossed) }
        #expect(conflict?.code == PhotoIndexError.search(.invalidQuery(.conflict(.screenshotsExcluded))).code)
        #expect(library.loaded.withLock { $0.isEmpty })
        #expect(photos.writer.startingWith == nil)
    }
}
