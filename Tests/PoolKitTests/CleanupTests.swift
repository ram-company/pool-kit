import CoreGraphics
import Foundation
import ImageIO
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
import PoolFolderSource
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Testing
import UniformTypeIdentifiers

@Suite struct CleanupTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-cleanup-\(UUID().uuidString)")

    private func picture(width: Int) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 12))
        return try #require(context.makeImage())
    }

    private func record(_ id: String, source: String, seconds: Double, favourite: Bool = false, width: Int = 16) -> PhotoRecord {
        PhotoRecord(
            id: id, source: source, contentSignature: "1", creationDate: Date(timeIntervalSince1970: seconds), modificationDate: nil,
            location: nil, kind: .photo, isScreenshot: false, isFavorite: favourite, pixelWidth: width, pixelHeight: 12, duration: .zero)
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func index(_ library: any AssetSource, rate: @escaping @Sendable (CGImage) async -> Double? = { Double($0.width) }) -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        // A wider picture rates better by default, so the test can tell which one won.
        config.ratePicture = rate
        return PhotoIndex(config: config)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFoldersPhotosHaveTheirFilesSizesAndOthersAreLeftOut() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appending(path: "photos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, width) in [("a.png", 16), ("b.png", 64)] {
            let destination = try #require(CGImageDestinationCreateWithURL(folder.appending(path: name) as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try picture(width: width), nil)
            #expect(CGImageDestinationFinalize(destination))
        }
        let source = try FolderSource(root: folder)
        let photos = index(source)
        let records = try await source.assets()
        let sizes = try await photos.byteSizes(of: records + [record("elsewhere", source: "folder:/nowhere", seconds: 0)])
        #expect(sizes.count == 2)
        for record in records {
            let onDisk = try URL(filePath: record.id).resourceValues(forKeys: [.fileSizeKey]).fileSize
            #expect(sizes[record.id] == onDisk)
        }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theBestShotIsAFavouriteWhenThereIsOneElseTheBestRatedAndOnlyOneStillShared() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = [
            record("a", source: "photos", seconds: 1, width: 40), record("b", source: "photos", seconds: 2, width: 90),
            record("c", source: "photos", seconds: 3, favourite: true, width: 20), record("d", source: "photos", seconds: 4, favourite: true, width: 30),
        ]
        let images = try Dictionary(uniqueKeysWithValues: records.map { ($0.id, try picture(width: $0.pixelWidth)) })
        let library = SharingSource(records: records, images: images)
        let photos = index(library)

        #expect(try await photos.bestShot(in: SimilarGroup(photos: Array(records[0...1]))).id == "b")
        // Favourites first, the better rated of them.
        #expect(try await photos.bestShot(in: SimilarGroup(photos: records)).id == "d")
        // One the person no longer shares is passed over.
        library.reshare(.only(["a", "b", "c"]))
        #expect(try await photos.bestShot(in: SimilarGroup(photos: records)).id == "c")
        // With no favourite left to load, the others are rated.
        library.reshare(.only(["a", "b"]))
        #expect(try await photos.bestShot(in: SimilarGroup(photos: records)).id == "b")
        library.reshare(.only([]))
        await #expect(throws: PhotoIndexError.self) { try await photos.bestShot(in: SimilarGroup(photos: records)) }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func whenNoPictureCanBeRatedTheNewestIsTheBestShot() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = [record("a", source: "photos", seconds: 1, width: 90), record("b", source: "photos", seconds: 2, width: 40)]
        let images = try Dictionary(uniqueKeysWithValues: records.map { ($0.id, try picture(width: $0.pixelWidth)) })
        let photos = index(SharingSource(records: records, images: images)) { _ in nil }
        #expect(try await photos.bestShot(in: SimilarGroup(photos: records)).id == "b")
    }
}
