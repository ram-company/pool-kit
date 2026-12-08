import CoreGraphics
import Foundation
import ImageIO
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
import PoolFolderSource
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import Testing

@Suite struct EmbeddingTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-embedding-\(UUID().uuidString)")

    private func image(red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return try #require(context.makeImage())
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func index() -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        return PhotoIndex(config: config)
    }

    @Test func anEmbeddingIsUnitLengthAndComparesOnlyWithItsOwnModel() throws {
        let a = try #require(Embedding(model: "m", values: [3, 4]))
        #expect(a.values == [0.6, 0.8])
        #expect(try #require(a.similarity(to: a)) > 0.9999)
        #expect(a.similarity(to: try #require(Embedding(model: "other", values: [3, 4]))) == nil)
        #expect(Embedding(model: "m", values: [0, 0]) == nil)
        #expect(Embedding(model: "m", values: [.nan, 1]) == nil)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Embedding.self, from: Data(#"{"model":"m","values":[0,0]}"#.utf8)) }
        #expect(try JSONDecoder().decode(Embedding.self, from: JSONEncoder().encode(a)) == a)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anImageATextAndTheirSimilaritiesComeFromTheConfigsModel() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = index()
        let red = try await photos.embedding(of: try image(red: 1, green: 0, blue: 0))
        #expect(red.model == photos.config.model.signature)
        let text = try await photos.embedding(of: "red")
        #expect(try #require(red.similarity(to: text)) > 0.99)
        let scores = try await photos.similarities(of: try image(red: 0, green: 0, blue: 1), to: ["red", "green", "blue"])
        #expect(scores.map { $0.rounded() } == [0, 0, 1])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPhotosEmbeddingIsTheIndexedVectorAndNilBeforeIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appending(path: "photos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var config = index().config
        config.photoLibrary = try FolderSource(root: folder)
        let photos = PhotoIndex(config: config)
        let green = try image(red: 0, green: 1, blue: 0)
        let destination = try #require(CGImageDestinationCreateWithURL(folder.appending(path: "green.png") as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, green, nil)
        #expect(CGImageDestinationFinalize(destination))
        try await photos.index()

        let record = try #require(try await photos.search(text: "green", limit: 1).matches.first?.photo)
        let stored = try #require(try await photos.embedding(of: record))
        #expect(try #require(stored.similarity(to: try await photos.embedding(of: green))) > 0.99)
        var unknown = record
        unknown.id = folder.appending(path: "missing.png").path
        #expect(try await photos.embedding(of: unknown) == nil)
    }
}
