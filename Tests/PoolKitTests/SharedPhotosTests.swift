import CoreGraphics
import Foundation
import ImageIO
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@testable import PoolFolderSource
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// Photos of solid colours, named by their colour.
enum Colours {
    static func library(_ colors: [String: (CGFloat, CGFloat, CGFloat)], albums: [PhotoAlbum] = [], refusal: SourceError? = nil) -> SharingSource {
        let records = colors.keys.sorted().enumerated().map { index, name in
            PhotoRecord(
                id: name, source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(index) * 86_400),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12, duration: .zero)
        }
        return SharingSource(records: records, albums: albums, images: colors.compactMapValues(image), refusal: refusal)
    }

    static func image(_ color: (CGFloat, CGFloat, CGFloat)) -> CGImage? {
        let context = CGContext(
            data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        return context?.makeImage()
    }
}

/// The colour backend, counting the images it embeds.
final class CountingBackend: EmbeddingBackend {
    let images = Mutex(0)
    var imageSide: CGFloat { 64 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { Encoder(base: ColorBackend.Encoder(), owner: self) }
    func embed(text: String) async throws(ModelError) -> [Float] { try await ColorBackend().embed(text: text) }

    struct Encoder: ImageEncoding {
        let base: ColorBackend.Encoder
        let owner: CountingBackend
        var batchSize: Int { base.batchSize }

        func embed(_ batch: [CGImage]) async throws(ModelError) -> [[Float]?] {
            owner.images.withLock { $0 += batch.count }
            return try await base.embed(batch)
        }
    }
}

@Suite struct SharedPhotosTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-shared-\(UUID().uuidString)")

    @available(macOS 26, iOS 26, visionOS 26, *) private func config(_ library: any AssetSource, backend: CountingBackend = CountingBackend()) -> PoolConfig {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in backend }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        return config
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func everything(_ index: PhotoIndex, limit: Int = 10, offset: Int = 0) async throws(PhotoIndexError) -> SearchResults {
        var query = PhotoQuery()
        query.from = .distantPast
        query.limit = limit
        query.offset = offset
        return try await index.search(query)
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func code(of query: PhotoQuery, in index: PhotoIndex) async -> String? {
        do throws(PhotoIndexError) {
            _ = try await index.search(query)
            return nil
        } catch {
            return error.code
        }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func photosThePersonStopsSharingLeaveSearchBeforeAnyPass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(
            ["red": (1, 0, 0), "green": (0, 1, 0), "blue": (0, 0, 1)],
            albums: [PhotoAlbum(id: "a1", title: "Blues", kind: .album, photoIDs: ["blue"])])
        let index = PhotoIndex(config: config(library))
        #expect(try await index.index().embedded == 3)
        var inAlbum = PhotoQuery()
        inAlbum.albums = ["Blues"]
        #expect(try await index.search(inAlbum).matches.map(\.photo.id) == ["blue"])

        library.share(.only(["red", "green"]))
        let results = try await index.search(text: "blue", limit: 3)
        #expect(Set(results.matches.map(\.photo.id)) == ["red", "green"])
        #expect(results.totalCount == 2)
        #expect(results.coverage.total == 2)
        #expect(await code(of: inAlbum, in: index) == "index.unknown_name")
        var similar = PhotoQuery()
        similar.similarTo = "blue"
        #expect(await code(of: similar, in: index) == "search.not_found")

        let first = try await everything(index, limit: 1)
        let second = try await everything(index, limit: 1, offset: 1)
        #expect(first.totalCount == 2)
        #expect(first.hasMore)
        #expect(!second.hasMore)
        #expect(Set(first.matches.map(\.photo.id) + second.matches.map(\.photo.id)) == ["red", "green"])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPhotoThePersonStopsSharingLeavesTheFileOfVectorsWithTheIndex() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0), "blue": (0, 0, 1)])
        let index = PhotoIndex(config: config(library))
        #expect(try await index.index().embedded == 3)
        let vectors = directory.appending(path: "index.sqlite.vectors")
        func bytes() throws -> Int { try #require(try FileManager.default.attributesOfItem(atPath: vectors.path)[.size] as? Int) }
        #expect(try await index.search(text: "blue", limit: 3).matches.first?.photo.id == "blue")
        let three = try bytes()
        #expect(try vectors.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        library.share(.only(["red", "green"]))
        #expect(Set(try await index.search(text: "blue", limit: 3).matches.map(\.photo.id)) == ["red", "green"])
        // One vector shorter: blue's is in neither the index nor the file a search reads.
        let two = try bytes()
        #expect(two < three)
        #expect((three - 64) / 3 == (two - 64) / 2)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anEmptySelectionLeavesNoPhotoAndAFolderBesideItStaysSearchable() async throws {
        let folder = directory.appendingPathExtension("folder")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try writePNG(try #require(Colours.image((0, 0, 1))), to: folder.appending(path: "blue.png"))
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0)])
        let index = PhotoIndex(config: config(library))
        #expect(try await index.index().embedded == 2)
        #expect(try await PhotoIndex(config: config(try FolderSource(root: folder))).index().embedded == 1)

        library.share(.only([]))
        let results = try await everything(index)
        #expect(results.matches.map { URL(filePath: $0.photo.id).lastPathComponent } == ["blue.png"])
        #expect(results.totalCount == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aLibraryThatCannotSayWhatItSharesIsWithheldAndKeptForWhenItCan() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0)])
        let index = PhotoIndex(config: config(library))
        #expect(try await index.index().embedded == 2)
        var red = PhotoQuery()
        red.texts = ["red"]

        library.share(.withheld(.access(.denied)))
        #expect(await code(of: red, in: index) == "source.access_denied")
        do throws(PhotoIndexError) {
            try await index.index()
            Issue.record("a pass ran on a library that withholds its photos")
        } catch {
            #expect(error.code == "source.access_denied")
        }
        library.share(.withheld(.unreadable("The Photos library is not available now.")))
        #expect(await code(of: red, in: index) == "source.unreadable")

        library.share(.all)
        #expect(try await everything(index).totalCount == 2)
        #expect(try await index.index().embedded == 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassRemovesWhatLeftTheSelectionEvenWhenItCannotIndex() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0)])
        let index = PhotoIndex(config: config(library))
        #expect(try await index.index().embedded == 2)

        let selection = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0)], refusal: .access(.limited))
        selection.share(.only(["red"]))
        let narrowed = PhotoIndex(config: config(selection))
        do throws(PhotoIndexError) {
            try await narrowed.index()
            Issue.record("a pass indexed a library that refuses it")
        } catch {
            #expect(error.code == "source.access_limited")
        }
        #expect(try await everything(index).matches.map(\.photo.id) == ["red"])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPhotoUnsharedWhileASearchRunsIsGoneFromItsCountsToo() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0), "blue": (0, 0, 1)])
        let index = PhotoIndex(config: config(library))
        #expect(try await index.index().embedded == 3)
        library.share(.only(["red", "green", "blue"]))
        library.share(afterNextRead: .only(["red", "green"]))
        var green = PhotoQuery()
        green.texts = ["green"]
        green.limit = 1
        let results = try await index.search(green)
        #expect(results.totalCount == 2)
        #expect(results.matches.map(\.photo.id) == ["green"])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aSelectionIsIndexedAndFullAccessLaterEmbedsOnlyWhatIsNew() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0), "blue": (0, 0, 1)])
        library.share(.only(["red", "green"]))
        let backend = CountingBackend()
        let index = PhotoIndex(config: config(library, backend: backend))
        #expect(try await index.index().embedded == 2)
        #expect(try await everything(index).totalCount == 2)

        library.share(.all)
        let upgrade = try await index.index()
        #expect(upgrade.embedded == 1)
        #expect(upgrade.sync["photos"]?.inserted == 1)
        #expect(backend.images.withLock { $0 } == 3)
        #expect(try await everything(index).totalCount == 3)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPhotoThatLeavesTheSelectionMidPassStaysPendingAndComesBackWhenSelectedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0)])
        library.share(afterNextListing: .only(["red"]))
        let index = PhotoIndex(config: config(library))
        let first = try await index.index()
        #expect(first.embedded == 1)
        #expect(first.failed == 0)
        #expect(first.unavailable == 1)

        library.share(.all)
        #expect(try await index.index().embedded == 1)
        #expect(try await everything(index).totalCount == 2)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aChangeDuringAPassReadsTheLibraryAgainBeforeItReturns() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0), "blue": (0, 0, 1)])
        library.share(.only(["red"]))
        library.share(afterNextListing: .only(["green", "blue"]), announced: true)
        let index = PhotoIndex(config: config(library))
        let summary = try await index.index()
        #expect(summary.embedded == 2)
        #expect(summary.sync["photos"]?.inserted == 3)
        #expect(summary.sync["photos"]?.total == 2)
        #expect(Set(try await everything(index).matches.map(\.photo.id)) == ["green", "blue"])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aSecondReadingOfTheLibraryKeepsTheCallsWorkLimit() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0), "blue": (0, 0, 1)])
        library.share(.only(["red"]))
        library.share(afterNextListing: .only(["red", "green", "blue"]), announced: true)
        var limited = config(library)
        limited.indexOptions.limit = 2
        #expect(try await PhotoIndex(config: limited).index().embedded == 2)
    }

    private func writePNG(_ image: CGImage, to url: URL) throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        try (data as Data).write(to: url)
    }
}
