import CoreGraphics
import Foundation
import ImageIO
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@testable import PoolFolderSource
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
@_spi(PoolCLI) import PoolPlacesTesting
import Synchronization
import Testing
import UniformTypeIdentifiers

/// Each image's average colour as its vector, and a colour's name as the vector of that colour.
struct ColorBackend: EmbeddingBackend {
    static let colors: [String: [Float]] = ["red": [1, 0, 0], "green": [0, 1, 0], "blue": [0, 0, 1]]

    var imageSide: CGFloat { 64 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { Encoder() }

    func embed(text: String) async throws(ModelError) -> [Float] {
        guard let vector = Self.colors[text] else { throw .loadFailed("no colour \(text)") }
        return vector
    }

    struct Encoder: ImageEncoding {
        var batchSize: Int { 2 }

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            images.map { image in
                var pixel = [UInt8](repeating: 0, count: 4)
                let drawn = pixel.withUnsafeMutableBytes { bytes -> Bool in
                    guard let context = CGContext(
                        data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
                    ) else { return false }
                    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    return true
                }
                return drawn ? pixel.prefix(3).map { Float($0) / 255 } : nil
            }
        }
    }
}

/// Place names that are always installed.
struct FixedPlaceNames: PlaceLookupLoading {
    var isInstalled: Bool { true }

    func lookup() throws(PlacesError) -> any PlaceLookup { FixedPlaceLookup([]) }
}

@Suite struct IndexAndSearchTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-index-\(UUID().uuidString)")

    private func writePNG(_ name: String, red: CGFloat, green: CGFloat, blue: CGFloat, in folder: URL) throws {
        let context = try #require(CGContext(
            data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(folder.appending(path: name) as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func fakeConfig(photos: URL) throws -> PoolConfig {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = try FolderSource(root: photos)
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        return config
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aConfigOfFakesIndexesAFolderIntoItsDirectoryAndSearchesIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = directory.appending(path: "photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try writePNG("red.png", red: 1, green: 0, blue: 0, in: photos)
        try writePNG("green.png", red: 0, green: 1, blue: 0, in: photos)
        try writePNG("blue.png", red: 0, green: 0, blue: 1, in: photos)

        let index = PhotoIndex(config: try fakeConfig(photos: photos))
        let summary = try await index.index()
        #expect(summary.embedded == 3)
        #expect(index.status == .ready(summary.progress))
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "index.sqlite").path))

        let results = try await index.search(text: "green", limit: 3)
        #expect(results.matches.map { URL(filePath: $0.photo.id).lastPathComponent }.first == "green.png")
        #expect(results.totalCount == 3)
        #expect((index.config.downloader as? CannedDownloader)?.requests.isEmpty == true)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func prepareInstallsThroughTheConfigsDownloaderAndSaysARetryCanWork() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = PoolConfig.testing(directory: directory)
        let offline = CannedDownloader()
        config.downloader = offline
        let index = PhotoIndex(config: config)
        do throws(PhotoIndexError) {
            try await index.prepare()
            Issue.record("prepare installed with no network")
        } catch {
            #expect(error.code == "model.download_failed")
            #expect(error.isRetryable)
        }
        #expect(!offline.requests.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassWaitsForNoOneWhileAnotherHoldsTheIndexAndBlankTextIsRefused() async throws {
        let photos = directory.appendingPathExtension("photos")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: photos)
        }
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        let config = try fakeConfig(photos: photos)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let held = try IndexLock(for: directory.appending(path: PhotoStore.fileName))
        do throws(PhotoIndexError) {
            try await PhotoIndex(config: config).index()
            Issue.record("a second pass ran beside the held lock")
        } catch {
            #expect(error.code == "index.indexer_running")
            #expect(error.isRetryable)
        }
        withExtendedLifetime(held) { }
        do throws(PhotoIndexError) {
            _ = try await PhotoIndex(config: config).search(text: "  ")
            Issue.record("blank text was searched")
        } catch {
            #expect(error.code == "search.invalid_query")
        }
    }

    /// The folder's open stays blocked through the whole test, as one macOS holds until the person answers.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassLeavesAFolderThatNeverAnswersBehindAndKeepsWhatItIndexed() async throws {
        let photos = directory.appendingPathExtension("photos")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: photos)
        }
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try writePNG("red.png", red: 1, green: 0, blue: 0, in: photos)
        try writePNG("green.png", red: 0, green: 1, blue: 0, in: photos)
        #expect(try await PhotoIndex(config: try fakeConfig(photos: photos)).index().embedded == 2)
        try writePNG("blue.png", red: 0, green: 0, blue: 1, in: photos)

        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        var config = try fakeConfig(photos: photos)
        let held = try FolderSource(root: photos, answerLimit: FolderSource.answerLimit, probe: { _ throws(SourceError) in gate.wait() }, sleep: { _ in })
        config.photoLibrary = held
        var index: PhotoIndex? = PhotoIndex(config: config)
        weak var left = index
        let summary = try await index?.index()
        #expect(summary?.notAnswering == [held.id])
        #expect(summary?.embedded == 0)
        index = nil
        #expect(left == nil)

        let results = try await PhotoIndex(config: try fakeConfig(photos: photos)).search(text: "green", limit: 3)
        #expect(results.matches.map { URL(filePath: $0.photo.id).lastPathComponent }.first == "green.png")
    }
}
