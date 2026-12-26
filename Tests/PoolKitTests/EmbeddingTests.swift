import CoreGraphics
import Foundation
import ImageIO
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
import PoolFolderSource
import Synchronization
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import Testing

/// An encoder that counts its loads, batches and unloads, and whose loads can wait or fail.
private final class CountingEncoder: ImageEncoding, Sendable {
    let counts = Mutex((loads: 0, batches: [Int](), unloads: 0))
    let failNextLoad = Mutex(false)

    var batchSize: Int { 2 }

    func load() async throws(PhotoIndexError) -> any ImageEncoding<PhotoIndexError> {
        try? await Task.sleep(for: .milliseconds(20))
        counts.withLock { $0.loads += 1 }
        if failNextLoad.withLock({ defer { $0 = false }; return $0 }) { throw .model(.loadFailed("test")) }
        return self
    }

    func embed(_ images: [CGImage]) async throws(PhotoIndexError) -> [[Float]?] {
        counts.withLock { $0.batches.append(images.count) }
        return images.map { [Float($0.width), 1] }
    }

    func unload() async { counts.withLock { $0.unloads += 1 } }
}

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

    @Test func theLeaseLoadsOnceForCallsThatOverlapRunsFullBatchesRetriesAFailedLoadAndLetsGoWhenIdle() async throws {
        let encoder = CountingEncoder()
        let lease = EncoderLease(idleTime: .milliseconds(100))
        let images = try (1...5).map { width in
            try #require(CGContext(
                data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        }
        async let first = lease.embed(images) { () async throws(PhotoIndexError) in try await encoder.load() }
        async let second = lease.embed([images[0]]) { () async throws(PhotoIndexError) in try await encoder.load() }
        let (many, one) = try await (first, second)
        #expect(many.map { $0?.first } == [1, 2, 3, 4, 5])
        #expect(one.map { $0?.first } == [1])
        #expect(encoder.counts.withLock { ($0.loads, $0.batches.sorted()) } == (1, [1, 1, 2, 2]))

        for _ in 0..<200 where encoder.counts.withLock({ $0.unloads }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(encoder.counts.withLock { $0.unloads } == 1)

        encoder.failNextLoad.withLock { $0 = true }
        await #expect(throws: PhotoIndexError.self) { try await lease.embed([images[0]]) { () async throws(PhotoIndexError) in try await encoder.load() } }
        _ = try await lease.embed([images[0]]) { () async throws(PhotoIndexError) in try await encoder.load() }
        #expect(encoder.counts.withLock { $0.loads } == 3)
    }

    /// A caller that leaves while the encoder loads is let go at once, as the model's stop, and the load goes on for the next call.
    @Test func aCallerThatLeavesDuringAColdLoadIsLetGoAtOnce() async throws {
        let lease = EncoderLease(idleTime: .seconds(60))
        let release = AsyncStream.makeStream(of: Void.self)
        let encoder = CountingEncoder()
        let image = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let load = { @Sendable () async throws(PhotoIndexError) -> any ImageEncoding<PhotoIndexError> in
            for await _ in release.stream { break }
            return try await encoder.load()
        }
        let caller = Task { try await lease.embed([image], load: load) }
        try await Task.sleep(for: .milliseconds(50))
        caller.cancel()
        await #expect { try await caller.value } throws: { ($0 as? PhotoIndexError)?.code == "model.cancelled" }
        release.continuation.yield()
        #expect(try await lease.embed([image], load: load).count == 1)
        #expect(encoder.counts.withLock { $0.loads } == 1)
    }

    @Test func aLoadThatFailedAfterItsCallerLeftIsTriedAgain() async throws {
        let lease = EncoderLease(idleTime: .seconds(60))
        let release = AsyncStream.makeStream(of: Void.self)
        let encoder = CountingEncoder()
        encoder.failNextLoad.withLock { $0 = true }
        let image = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let caller = Task {
            try await lease.embed([image]) { () async throws(PhotoIndexError) in
                for await _ in release.stream { break }
                return try await encoder.load()
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        caller.cancel()
        await #expect(throws: PhotoIndexError.self) { try await caller.value }
        release.continuation.yield()
        while encoder.failNextLoad.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await lease.embed([image]) { () async throws(PhotoIndexError) in try await encoder.load() }.count == 1)
    }

    /// A pass stopped during its encoders' load leaves the load running for the next pass; when none comes, the
    /// encoders are unloaded as it ends, not left to whoever drops them last.
    @Test func aPassLoadNobodyTakesOverIsUnloadedWhenItEnds() async throws {
        let load = EncoderLoad()
        let encoder = CountingEncoder()
        let release = AsyncStream.makeStream(of: Void.self)
        let pass = Task {
            try await load.encoders(count: 1) { () async -> EncoderLoad.Loaded in
                for await _ in release.stream { break }
                do throws(PhotoIndexError) { return .success([try await encoder.load()]) } catch { return .failure(error) }
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        pass.cancel()
        await #expect(throws: PhotoIndexError.self) { try await pass.value }
        release.continuation.yield()
        for _ in 0..<200 where encoder.counts.withLock({ $0.unloads }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(encoder.counts.withLock { ($0.loads, $0.unloads) } == (1, 1))
    }

    /// No image, no model: nothing is loaded or even made.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func noImagesNeedNoModel() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = index().config
        config.makeEmbedding = { _ throws(ModelError) in throw .notInstalled("no model on this device") }
        #expect(try await PhotoIndex(config: config).embeddings(of: []).isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func severalImagesComeBackInTheirOrder() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = index()
        let colors = try [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 0, 0), (0, 0, 1)].map { try image(red: $0.0, green: $0.1, blue: $0.2) }
        let embeddings = try await photos.embeddings(of: colors)
        let red = try await photos.embedding(of: "red"), blue = try await photos.embedding(of: "blue")
        #expect(embeddings.map { ($0.similarity(to: red) ?? 0).rounded() } == [1, 0, 0, 1, 0])
        #expect(embeddings.map { ($0.similarity(to: blue) ?? 0).rounded() } == [0, 0, 1, 0, 1])
        #expect(try await photos.embeddings(of: []).isEmpty)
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
