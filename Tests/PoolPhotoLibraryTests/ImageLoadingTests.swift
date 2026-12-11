import CoreGraphics
import Foundation
import ImageIO
@testable import PoolPhotoLibrary
import PoolSources
import PoolSourcesTesting
import Synchronization
import Testing
import UniformTypeIdentifiers

/// Every picture, file and video the Photos source reads comes from its loader, asked as PhotoKit was asked before.
struct ImageLoadingTests {
    static func record(_ id: String, width: Int = 400, height: Int = 300, kind: PhotoKind = .photo) -> PhotoRecord {
        PhotoRecord(
            id: id, source: PhotoLibrarySource.sourceID, contentSignature: "1", creationDate: nil, modificationDate: nil, location: nil,
            kind: kind, isScreenshot: false, isFavorite: false, pixelWidth: width, pixelHeight: height, duration: .seconds(2),
        )
    }

    static func picture(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    static func png(width: Int, height: Int) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try picture(width: width, height: height), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// A loader that answers only once it is cancelled.
    struct SilentLoader: ImageLoading {
        func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage { try await never() }
        func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data { try await never() }
        func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL { try await never() }

        private func never<T>() async throws(ImageFailure) -> T {
            try? await Task.sleep(for: .seconds(60))
            throw .cancelled
        }
    }

    @Test func aPictureToLookAtComesFromTheLoaderAtItsFittedSize() async throws {
        let loader = FixedImageLoader(images: ["a": try Self.picture(width: 200, height: 150)])
        let source = PhotoLibrarySource(images: loader)
        let photo = Self.record("a")

        _ = try await source.image(for: photo, longSide: 200)
        _ = await source.localImage(for: photo, longSide: 200)
        _ = try await source.onDeviceImage(for: photo, longSide: 800)

        #expect(loader.calls == [
            .image("a", ImageRequest(size: CGSize(width: 200, height: 150), allowsNetwork: true)),
            .image("a", ImageRequest(size: CGSize(width: 200, height: 150))),
            .image("a", ImageRequest(size: CGSize(width: 400, height: 300))),
        ])
    }

    @Test func aLoadersFailureIsWhatTheViewerHears() async {
        let source = PhotoLibrarySource(images: FixedImageLoader(failure: .notOnDevice))
        await #expect(throws: ImageFailure.notOnDevice) { try await source.onDeviceImage(for: Self.record("a"), longSide: 200) }
    }

    @Test func eachIndexingStageAsksForItsOwnDelivery() async throws {
        let loader = FixedImageLoader(images: ["a": try Self.picture(width: 133, height: 100)])
        let source = PhotoLibrarySource(images: loader)
        let size = CGSize(width: 133, height: 100)

        for stage in PhotoLibrarySource.FetchStage.allCases {
            #expect(try await source.indexingImage(for: Self.record("a"), side: 100, stage: stage, timeout: .seconds(5)) != nil)
        }
        #expect(loader.calls == [
            .image("a", ImageRequest(size: size)),
            .image("a", ImageRequest(size: size, delivery: .quick, resizesExactly: false)),
            .image("a", ImageRequest(size: size, allowsNetwork: true)),
        ])
    }

    /// A photo the library no longer gives stays pending; one it cannot give now is simply not there.
    @Test func aMissingPhotoStaysPendingAndAnUnreadableOneIsNotThere() async throws {
        let missing = PhotoLibrarySource(images: FixedImageLoader())
        await #expect(throws: LoadTimedOut.self) { try await missing.indexingImage(for: Self.record("a"), side: 100, stage: .localFull, timeout: .seconds(5)) }
        let unreadable = PhotoLibrarySource(images: FixedImageLoader(failure: .unreadable("broken")))
        #expect(try await unreadable.indexingImage(for: Self.record("a"), side: 100, stage: .localFull, timeout: .seconds(5)) == nil)
    }

    /// A loader that gives up on its own is heard as the source's own deadline: the photo is tried again on a later pass.
    @Test func aLoaderThatRunsOutOfTimeLeavesThePhotoPending() async {
        let source = PhotoLibrarySource(images: FixedImageLoader(failure: .timedOut))
        await #expect(throws: LoadTimedOut.self) { try await source.indexingImage(for: Self.record("a"), side: 100, stage: .iCloud, timeout: .seconds(5)) }
        await #expect(throws: LoadTimedOut.self) { try await source.videoFrames(for: Self.record("v", kind: .video), side: 100, lane: .local) }
    }

    /// Photos' own small copies stand in for PhotoKit's pictures only; a host's own loader is always asked.
    @Test func onlyPhotoKitsLoaderReadsPhotosOwnCopies() {
        #expect(PhotoLibrarySource().readsLibraryCopies)
        #expect(PhotoLibrarySource(images: .photoKit()).readsLibraryCopies)
        #expect(!PhotoLibrarySource(images: FixedImageLoader()).readsLibraryCopies)
    }

    @Test func aLoadThatRunsOutOfTimeIsGivenUp() async {
        let source = PhotoLibrarySource(images: SilentLoader())
        let start = ContinuousClock.now
        await #expect(throws: LoadTimedOut.self) { try await source.indexingImage(for: Self.record("a"), side: 100, stage: .iCloud, timeout: .milliseconds(50)) }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    /// A loader whose call blocks its thread until `release()`, as a busy Photos holds `fetchAssets`.
    final class BlockingLoader: ImageLoading {
        let gate = DispatchSemaphore(value: 0)

        func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage { try block() }
        func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data { try block() }
        func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL { try block() }
        func release() { for _ in 0..<8 { gate.signal() } }

        private func block<T>() throws(ImageFailure) -> T {
            gate.wait()
            throw .cancelled
        }
    }

    /// A loader that answers at once but whose look at the photo as it is now blocks, as `fetchAssets` did on the phone.
    final class BlockingLookup: ImageLoading, CurrentPhotos {
        let gate = DispatchSemaphore(value: 0)

        func current(_ photo: PhotoRecord) async -> PhotoRecord {
            block()
            return photo
        }

        private func block() { gate.wait() }

        func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage { throw .notOnDevice }
        func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data { throw .notOnDevice }
        func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL { throw .notOnDevice }
        func release() { for _ in 0..<8 { gate.signal() } }
    }

    @Test func aBlockedLookOfThePhotoAsItIsNowIsInsideTheTimeLimit() async {
        let loader = BlockingLookup()
        let releasing = Task.detached {
            try? await Task.sleep(for: .seconds(5))
            loader.release()
        }
        defer { releasing.cancel(); loader.release() }
        let source = PhotoLibrarySource(images: loader)
        let start = ContinuousClock.now
        await #expect(throws: LoadTimedOut.self) {
            try await source.indexingImage(for: Self.record("a"), side: 100, stage: .localFull, timeout: .milliseconds(200))
        }
        #expect(await source.fetch(Self.record("a"), shortSide: 100, strategy: .image, network: false, timeout: .milliseconds(200)) == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    /// Lets `loader` go after `delay`, so a test that waits for it ends either way.
    static func releasing(_ loader: BlockingLoader, after delay: Duration = .seconds(5)) -> Task<Void, Never> {
        Task.detached {
            try? await Task.sleep(for: delay)
            loader.release()
        }
    }

    @Test func aLoadBlockedInPhotoKitIsGivenUpAtItsTimeLimit() async {
        let loader = BlockingLoader()
        let releasing = Self.releasing(loader)
        defer { releasing.cancel(); loader.release() }
        let source = PhotoLibrarySource(images: loader)
        let start = ContinuousClock.now
        await #expect(throws: LoadTimedOut.self) {
            try await source.indexingImage(for: Self.record("a"), side: 100, stage: .localFull, timeout: .milliseconds(200))
        }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func aStopEndsALoadBlockedInPhotoKit() async throws {
        let loader = BlockingLoader()
        let releasing = Self.releasing(loader)
        defer { releasing.cancel(); loader.release() }
        let source = PhotoLibrarySource(images: loader)
        let start = ContinuousClock.now
        let load = Task { try await source.indexingImage(for: Self.record("a"), side: 100, stage: .localFull, timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(100))
        load.cancel()
        #expect(try await load.value == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    /// The copy on the device first, then one at the job's size from iCloud; a photo Photos no longer has is left at that.
    @Test func aJobReadsTheCopyOnTheDeviceThenASizedOneFromICloud() async throws {
        let loader = FixedImageLoader(data: ["a": try Self.png(width: 400, height: 300)])
        let source = PhotoLibrarySource(images: loader)

        #expect(await source.jobImage(for: Self.record("a"), side: 300, network: true) == nil)
        #expect(loader.calls == [
            .image("a", ImageRequest(size: CGSize(width: 400, height: 300))),
            .image("a", ImageRequest(size: CGSize(width: 400, height: 300), allowsNetwork: true)),
        ])

        let offline = FixedImageLoader()
        #expect(await PhotoLibrarySource(images: offline).jobImage(for: Self.record("a"), side: 300, network: false) == nil)
        #expect(offline.calls.count == 1)
    }

    /// A photo only in iCloud comes as a picture at the job's size, and its file is not fetched.
    @Test func aJobDownloadsACopyAtItsSizeBeforeThePhotosFile() async throws {
        let loader = NetworkOnlyLoader(image: try Self.picture(width: 400, height: 300))
        let source = PhotoLibrarySource(images: loader)
        let image = try #require(await source.jobImage(for: Self.record("a"), side: 300, network: true))
        #expect((image.width, image.height) == (400, 300))
        #expect(loader.requests.withLock { $0 } == [false, true])
        #expect(loader.dataRequests.withLock { $0 } == 0)
    }

    /// A copy answered too small is fetched as the photo's file; one that never comes leaves the photo for the next job.
    @Test func aJobFetchesTheFileOnlyWhenTheSizedCopyIsTooSmall() async throws {
        let small = NetworkOnlyLoader(image: try Self.picture(width: 40, height: 30), data: try Self.png(width: 400, height: 300))
        let image = try #require(await PhotoLibrarySource(images: small).jobImage(for: Self.record("a"), side: 300, network: true))
        #expect((image.width, image.height) == (400, 300))
        #expect(small.dataRequests.withLock { $0 } == 1)

        let failing = NetworkOnlyLoader(image: nil, data: try Self.png(width: 400, height: 300))
        #expect(await PhotoLibrarySource(images: failing).jobImage(for: Self.record("a"), side: 300, network: true) == nil)
        #expect(failing.dataRequests.withLock { $0 } == 0)
    }

    /// Without PhotoKit underneath, the two ways of asking for the encoded photo are one.
    @Test func theEncodedPhotoComesFromTheLoaderDownsampled() async throws {
        let bytes = try Self.png(width: 400, height: 300)
        let loader = FixedImageLoader(data: ["a": bytes])
        let source = PhotoLibrarySource(images: loader)

        for strategy in [PhotoLibrarySource.FetchStrategy.imageData, .resource] {
            let fetched = try #require(await source.fetch(Self.record("a"), shortSide: 150, strategy: strategy, network: true, timeout: .seconds(5)))
            #expect((fetched.image.width, fetched.image.height, fetched.bytes) == (200, 150, bytes.count))
        }
        #expect(loader.calls == Array(repeating: .data("a", ImageDataRequest(allowsNetwork: true)), count: 2))
    }

    @Test func aVideosFrameIsReadFromTheLoadersFile() async {
        let loader = FixedImageLoader()
        _ = await PhotoLibrarySource(images: loader).videoFrame(for: Self.record("v", kind: .video), at: .seconds(1), longSide: 200)
        #expect(loader.calls == [.videoFile("v", allowsNetwork: true)])
    }

    /// PhotoKit answers sooner only for the very request it prepared, so photos are prepared at the size a viewer asks.
    @Test func preheatingAsksTheLoaderForWhatAViewerWillAsk() {
        let loader = FixedImageLoader()
        let source = PhotoLibrarySource(images: loader)
        let wide = [Self.record("a"), Self.record("c")], tall = Self.record("b", width: 300, height: 400)

        source.startPreheating([wide[0], tall, wide[1]], longSide: 200)
        source.stopPreheating([tall], longSide: 200)
        source.stopPreheating()

        #expect(Set(loader.calls.prefix(2)) == [
            .startPreheating(["a", "c"], ImageRequest(size: CGSize(width: 200, height: 150))),
            .startPreheating(["b"], ImageRequest(size: CGSize(width: 150, height: 200))),
        ])
        #expect(Array(loader.calls.dropFirst(2)) == [.stopPreheating(["b"], ImageRequest(size: CGSize(width: 150, height: 200))), .stopAllPreheating])
    }

    final class CountingCurrentLoader: ImageLoading, CurrentPhotos {
        let backing: FixedImageLoader
        let currentCalls = Mutex(0)

        init(data: [String: Data]) { backing = FixedImageLoader(data: data) }

        func current(_ photo: PhotoRecord) async -> PhotoRecord {
            currentCalls.withLock { $0 += 1 }
            return photo
        }

        /// Photos has no picture to draw, though the file serves.
        func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage {
            do { return try await backing.image(for: photo, request: request) } catch { throw .unreadable("no picture") }
        }

        func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data {
            try await backing.data(for: photo, request: request)
        }

        func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL {
            try await backing.videoFile(for: photo, allowsNetwork: allowsNetwork)
        }
    }

    @Test func aJobResolvesCurrentSizeOnceAcrossFallbacks() async throws {
        let loader = CountingCurrentLoader(data: ["a": try Self.png(width: 400, height: 300)])
        let source = PhotoLibrarySource(images: loader)
        let image = try #require(await source.jobImage(for: Self.record("a"), side: 300, network: true))
        #expect((image.width, image.height) == (400, 300))
        #expect(loader.currentCalls.withLock { $0 } == 1)
    }

    @Test func assetCacheBoundsAndExpiresPrefetchedHandles() {
        let cache = AssetCache<Int>(maxCount: 2, ttl: .seconds(10))
        let start = ContinuousClock.now
        cache.insert(["a": 1, "b": 2], revision: 1, now: start)
        #expect(cache.get("a", revision: 1, now: start.advanced(by: .seconds(5))) == 1)
        #expect(cache.get("b", revision: 1, now: start.advanced(by: .seconds(5))) == 2)
        // Inserting past maxCount evicts the previous page so memory stays bounded.
        cache.insert(["c": 3], revision: 1, now: start.advanced(by: .seconds(5)))
        #expect(cache.get("a", revision: 1, now: start.advanced(by: .seconds(5))) == nil)
        #expect(cache.get("c", revision: 1, now: start.advanced(by: .seconds(5))) == 3)
        // Expired entries are dropped on read.
        #expect(cache.get("c", revision: 1, now: start.advanced(by: .seconds(20))) == nil)
        cache.insert(["d": 4], revision: 1, now: start.advanced(by: .seconds(20)))
        cache.clear()
        #expect(cache.get("d", revision: 1, now: start.advanced(by: .seconds(20))) == nil)
    }

    /// A handle is a snapshot of the photo: after any change to the library it is fetched again.
    @Test func aLibraryChangeDropsPrefetchedHandles() {
        let cache = AssetCache<Int>()
        cache.insert(["a": 1], revision: 1)
        #expect(cache.get("a", revision: 2) == nil)
        #expect(cache.get("a", revision: 1) == nil)
        // Fetched across a change: kept under the revision before it, so the current revision never reads it.
        cache.insert(["b": 2], revision: 2)
        cache.insert(["c": 3], revision: 2)
        #expect(cache.get("b", revision: 3) == nil && cache.get("c", revision: 3) == nil)
    }
}

/// Answers a picture only when the request may use the network, as Photos does for a photo only in iCloud.
private final class NetworkOnlyLoader: ImageLoading {
    let image: CGImage?
    let file: Data?
    let requests = Mutex([Bool]())
    let dataRequests = Mutex(0)

    /// Without `image`, the download fails as one with no network does.
    init(image: CGImage?, data: Data? = nil) {
        self.image = image
        file = data
    }

    func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage {
        requests.withLock { $0.append(request.allowsNetwork) }
        guard request.allowsNetwork else { throw .missing }
        guard let image else { throw .notOnDevice }
        return image
    }

    func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data {
        dataRequests.withLock { $0 += 1 }
        guard let file else { throw .missing }
        return file
    }

    func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL { throw .missing }
}
