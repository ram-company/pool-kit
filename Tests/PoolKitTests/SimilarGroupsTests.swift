import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Testing

@Suite struct SimilarGroupsTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-groups-\(UUID().uuidString)")

    /// Red, green and blue pictures taken at the given seconds; ColorBackend makes each colour its own unit vector.
    private func library(_ photos: [(id: String, seconds: Double, color: (CGFloat, CGFloat, CGFloat))]) throws -> SharingSource {
        var images = [String: CGImage]()
        let records = try photos.map { photo in
            let context = try #require(CGContext(
                data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: photo.color.0, green: photo.color.1, blue: photo.color.2, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
            images[photo.id] = context.makeImage()
            let date = Date(timeIntervalSince1970: 1_000 + photo.seconds)
            return PhotoRecord(
                id: photo.id, source: "photos", contentSignature: "1", creationDate: date, modificationDate: nil, location: nil,
                kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12, duration: .zero)
        }
        return SharingSource(records: records, images: images)
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func index(_ source: SharingSource, in folder: String = "first") -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory.appending(path: folder))
        config.photoLibrary = source
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        return PhotoIndex(config: config)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func lookalikesTakenCloseTogetherGroupAndOnlySharedPhotosCount() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let red = (CGFloat(1), CGFloat(0), CGFloat(0)), green = (CGFloat(0), CGFloat(1), CGFloat(0)), blue = (CGFloat(0), CGFloat(0), CGFloat(1))
        let source = try library([
            ("a", 0, red), ("b", 30, red), ("c", 40, blue), ("d", 200, red), ("e", 210, green), ("f", 220, green),
        ])
        let photos = index(source)
        try await photos.index()

        #expect(try await photos.similarGroups().map { $0.photos.map(\.id) } == [["a", "b"], ["e", "f"]])
        #expect(try await photos.similarGroups(window: .seconds(300)).map { $0.photos.map(\.id) } == [["a", "b", "d"], ["e", "f"]])

        source.share(.only(["a", "c", "d", "e", "f"]))
        #expect(try await photos.similarGroups().map(\.id) == ["e"])
        // b alone links a to c; it leaves once the selection has been read, so the grouping runs again without it.
        let bridged = try library([("a", 0, (1, 0, 0)), ("b", 10, (1, 1, 0)), ("c", 20, (0, 1, 0))])
        let other = index(bridged, in: "bridged")
        try await other.index()
        #expect(try await other.similarGroups(minimumSimilarity: 0.7).map { $0.photos.map(\.id) } == [["a", "b", "c"]])
        bridged.share(afterNextRead: .only(["a", "c"]))
        #expect(try await other.similarGroups(minimumSimilarity: 0.7).isEmpty)

        source.share(.withheld(.unreadable("not now")))
        await #expect(throws: PhotoIndexError.self) { try await photos.similarGroups() }
    }

    /// Filters are checked as for every other reader of them: dates out of order and a blank word are refused.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func filtersThatCannotBeReadAreRefused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = index(SharingSource(records: [], images: [:]))
        var crossed = PhotoQuery()
        (crossed.from, crossed.to) = (Date(timeIntervalSince1970: 10), Date(timeIntervalSince1970: 5))
        var blank = PhotoQuery()
        blank.words = [" "]
        for query in [crossed, blank] {
            await #expect { try await photos.similarGroups(in: query) } throws: { ($0 as? PhotoIndexError)?.code == "search.invalid_query" }
        }
    }
}
