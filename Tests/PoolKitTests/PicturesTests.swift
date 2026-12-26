import CoreGraphics
import Foundation
import ImageIO
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// A Photos-like source whose loads wait until the test opens them, counting each one, and whose person
/// changes what they share as Photos with selected photos does.
final class GatedSource: AssetSource {
    let id = "photos"
    let records: [PhotoRecord]
    private let pictures: [String: CGImage]
    private let state = Mutex<(open: Bool, waiting: [CheckedContinuation<Void, Never>], shared: ReadablePhotos, revision: Int, loads: Int)>(
        (true, [], .all, 0, 0))
    /// What a load of each photo fails with instead of giving its picture.
    let failures = Mutex<[String: ImageFailure]>([:])
    private let started: AsyncStream<Void>.Continuation
    /// One element each time a load reaches the source.
    let loadsStarted: AsyncStream<Void>

    /// Whether photos can live in a remote store, as Photos' can: the copy on the device then has reads of its own.
    let hasRemoteStore: Bool
    /// Photos whose pictures are in the remote store only.
    let remoteOnly = Mutex<Set<String>>([])
    enum Read: Hashable { case local(Int), onDevice(Int), remote(Int) }
    private let recorded = Mutex<[Read]>([])
    /// Every picture read with the side asked, in the order they came.
    var reads: [Read] { recorded.withLock { $0 } }

    init(_ colours: [String: UInt8], hasRemoteStore: Bool = false) {
        self.hasRemoteStore = hasRemoteStore
        records = colours.keys.sorted().map { id in
            PhotoRecord(
                id: id, source: "photos", contentSignature: "400x300", creationDate: nil, modificationDate: nil, location: nil, kind: .photo,
                isScreenshot: false, isFavorite: false, pixelWidth: 400, pixelHeight: 300, duration: .zero)
        }
        pictures = colours.compactMapValues { solid(red: $0, width: 400, height: 300) }
        (loadsStarted, started) = AsyncStream.makeStream()
    }

    var loads: Int { state.withLock { $0.loads } }
    /// Whether any read of the selection or of a picture ran on the main thread.
    let ranOnMain = Mutex(false)
    private func note() { if Thread.isMainThread { ranOnMain.withLock { $0 = true } } }
    func record(_ id: String) -> PhotoRecord { records.first { $0.id == id }! }
    func close() { state.withLock { $0.open = false } }

    func open() {
        let waiting = state.withLock { state in
            state.open = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    /// Shares `readable` and moves the revision, as Photos' change observer does.
    func reshare(_ readable: ReadablePhotos) {
        state.withLock {
            $0.shared = readable
            $0.revision += 1
        }
    }

    var changeRevision: Int { state.withLock { $0.revision } }
    func readable() async -> ReadablePhotos {
        note()
        return state.withLock { $0.shared }
    }
    /// How many times the source's live access check ran.
    let accessChecks = Mutex(0)
    func requireAccess() throws(SourceError) { accessChecks.withLock { $0 += 1 } }
    func assets() async throws(SourceError) -> [PhotoRecord] { records }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        recorded.withLock { $0.append(.remote(Int(longSide))) }
        return try await load(asset)
    }

    func onDeviceImage(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        guard hasRemoteStore else { return try await image(for: asset, longSide: longSide) }
        recorded.withLock { $0.append(.onDevice(Int(longSide))) }
        if remoteOnly.withLock({ $0.contains(asset.id) }) { throw .notOnDevice }
        return try await load(asset)
    }

    /// Never held back: the copy on the device answers while a sharp load waits.
    func localImage(for asset: PhotoRecord, longSide: CGFloat) async -> CGImage? {
        guard hasRemoteStore else { return try? await image(for: asset, longSide: longSide) }
        note()
        recorded.withLock { $0.append(.local(Int(longSide))) }
        return remoteOnly.withLock { $0.contains(asset.id) } ? nil : pictures[asset.id]
    }

    private func load(_ asset: PhotoRecord) async throws(ImageFailure) -> CGImage {
        note()
        state.withLock { $0.loads += 1 }
        started.yield()
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.open { state.waiting.append(continuation) }
                return state.open
            }
            if isOpen { continuation.resume() }
        }
        if let failure = failures.withLock({ $0[asset.id] }) { throw failure }
        guard let image = pictures[asset.id] else { throw .missing }
        return image
    }
}

@Suite(.timeLimit(.minutes(1))) struct PicturesTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-pictures-\(UUID().uuidString)")

    @available(macOS 26, iOS 26, visionOS 26, *) private func index(_ source: GatedSource) -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = source
        return PhotoIndex(config: config)
    }

    /// Every step the stream gives, and the error it ends with.
    @available(macOS 26, iOS 26, visionOS 26, *)
    private func read(_ steps: PictureSteps) async -> (steps: [PictureStep], error: PhotoIndexError?) {
        var given = [PictureStep]()
        do throws(PhotoIndexError) {
            for try await step in steps { given.append(step) }
        } catch {
            return (given, error)
        }
        return (given, nil)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aThumbnailIsFittedLoadedOnceAndServedFromTheStoreAfter() async throws {
        let source = GatedSource(["red": 200])
        let photos = index(source)
        let image = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        #expect(image.width == 88 && image.height == 66 && red(of: image) == 200)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        _ = try await index(source).thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        #expect(source.loads == 1)
        let whole = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 4000, height: 4000))
        #expect(whole.width == 400 && whole.height == 300)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPictureFitsBothSidesOfItsBox() async throws {
        let source = GatedSource(["red": 10])
        let photos = index(source)
        let wide = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 300, height: 100))
        #expect(wide.width == 133 && wide.height == 100)
        let square = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 300, height: 300))
        #expect(square.width == 300 && square.height == 225)
        #expect(source.loads == 2)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func everyIndexOfADirectorySharesOneMemoryPolicy() {
        let source = GatedSource(["red": 10])
        let grid = index(source), detail = index(source)
        grid.memoryPolicy = .minimal
        #expect(detail.memoryPolicy == .minimal)
        detail.memoryPolicy = .normal
        #expect(grid.memoryPolicy == .normal)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPhotoTheIndexNoLongerHoldsLeavesTheStoreAtThePass() async throws {
        let library = Colours.library(["red": (1, 0, 0), "blue": (0, 0, 1)])
        let store = InMemoryThumbnailStore()
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in CountingBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.thumbnails = store
        let photos = PhotoIndex(config: config)
        try await photos.index()
        let red = try #require(library.records.first { $0.id == "red" })
        _ = try await photos.thumbnail(for: red, fitting: CGSize(width: 8, height: 8))
        #expect(store.storedKeys.contains { $0.photo == "red" })
        library.reshare(.only(["blue"]))
        try await photos.index()
        #expect(!store.storedKeys.contains { $0.photo == "red" })
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPictureFromAFolderIsLoadedThroughItsOwnSource() async throws {
        let folder = directory.appending(path: "folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "blue.png")
        try png(solid(red: 30, width: 200, height: 100)).write(to: file)
        let photo = PhotoRecord(
            id: file.path, source: AssetSources.folderIDPrefix + folder.path, contentSignature: "200x100", creationDate: nil, modificationDate: nil,
            location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 200, pixelHeight: 100, duration: .zero)
        let image = try await index(GatedSource([:])).thumbnail(for: photo, fitting: CGSize(width: 50, height: 50))
        #expect(image.width == 50 && image.height == 25)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func callersAskingAtOnceShareOneLoad() async throws {
        let source = GatedSource(["red": 10])
        let photos = index(source)
        source.close()
        photos.prefetchThumbnails(for: [source.record("red")], fitting: CGSize(width: 300, height: 300))
        let stream = photos.images(for: source.record("red"), fitting: CGSize(width: 300, height: 300))
        source.open()
        let (steps, error) = await read(stream)
        #expect(error == nil)
        // The shared load may have kept its small copy before the stream looked for one: it ends sharp either way.
        #expect(steps.last?.isDegraded == false && steps.last?.image.width == 300)
        #expect(source.loads == 1)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func theStreamGivesTheStoredSmallThumbnailFirstThenTheSharpOne() async throws {
        let source = GatedSource(["red": 40])
        let photos = index(source)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        photos.memoryPolicy = .minimal
        // Held, so the sharp picture cannot come first: the small one is left out when it does.
        source.close()
        var steps = photos.images(for: source.record("red"), fitting: CGSize(width: 300, height: 300)).makeAsyncIterator()
        let small = try #require(try await steps.next())
        #expect(small.isDegraded && small.image.width == 88)
        source.open()
        let sharp = try #require(try await steps.next())
        #expect(!sharp.isDegraded && sharp.image.width == 300)
        let end = try await steps.next()
        #expect(end == nil)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPhotoNeverShownComesSmallFromTheDeviceWhileTheSharpOneLoads() async throws {
        let source = GatedSource(["red": 40], hasRemoteStore: true)
        let photos = index(source)
        source.close()
        var steps = photos.images(for: source.record("red"), fitting: CGSize(width: 300, height: 300)).makeAsyncIterator()
        let small = try #require(try await steps.next())
        #expect(small.isDegraded && small.image.width == 88 && red(of: small.image) == 40)
        source.open()
        let sharp = try #require(try await steps.next())
        #expect(!sharp.isDegraded && sharp.image.width == 300)
        let end = try await steps.next()
        #expect(end == nil)
        #expect(Set(source.reads) == [.local(88), .onDevice(300)] && source.reads.count == 2)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func theSmallCopyOfAPhotoThatScrolledAwayIsKeptForItsReturn() async throws {
        let source = GatedSource(["red": 40], hasRemoteStore: true)
        let photos = index(source)
        let size = CGSize(width: 300, height: 300)
        source.close()
        let (seen, shown) = AsyncStream<Bool>.makeStream()
        let glimpse = Task {
            for try await step in photos.images(for: source.record("red"), fitting: size) { shown.yield(step.isDegraded) }
        }
        var first = seen.makeAsyncIterator()
        #expect(await first.next() == true)
        // The cell scrolls away before its sharp picture came.
        glimpse.cancel()
        _ = await glimpse.result
        photos.memoryPolicy = .minimal
        var steps = photos.images(for: source.record("red"), fitting: size).makeAsyncIterator()
        let small = try #require(try await steps.next())
        #expect(small.isDegraded && small.image.width == 88)
        #expect(source.reads.filter { $0 == .local(88) }.count == 1)
        source.open()
        let sharp = try #require(try await steps.next())
        #expect(!sharp.isDegraded)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aSharpPictureIsAskedOfTheDeviceAndOfTheRemoteStoreOnlyWhenItIsNotThere() async throws {
        let source = GatedSource(["blue": 20, "red": 10], hasRemoteStore: true)
        source.remoteOnly.withLock { $0 = ["blue"] }
        let photos = index(source)
        let size = CGSize(width: 88, height: 88)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: size)
        #expect(source.reads == [.onDevice(88)])
        let blue = try await photos.thumbnail(for: source.record("blue"), fitting: size)
        #expect(red(of: blue) == 20)
        #expect(source.reads == [.onDevice(88), .onDevice(88), .remote(88)])
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPhotoNoLongerSharedIsNotReadFromTheDeviceEither() async {
        let source = GatedSource(["red": 1], hasRemoteStore: true)
        source.reshare(.only([]))
        let (steps, error) = await read(index(source).images(for: source.record("red"), fitting: CGSize(width: 300, height: 300)))
        #expect(steps.isEmpty && error?.code == "picture.missing")
        #expect(source.reads.isEmpty)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPrefetchCancelledWhileAnotherCallerWaitsLeavesItsLoadRunning() async throws {
        let source = GatedSource(["red": 50])
        let photos = index(source)
        source.close()
        let size = CGSize(width: 300, height: 300)
        photos.prefetchThumbnails(for: [source.record("red")], fitting: size)
        let stream = photos.images(for: source.record("red"), fitting: size)
        photos.cancelPrefetch(for: [source.record("red")], fitting: size)
        source.open()
        let (steps, error) = await read(stream)
        #expect(error == nil)
        #expect(steps.last?.image.width == 300)
        #expect(source.loads == 1)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aCancelledCallerReturnsAtOnceWhileOthersStillWait() async throws {
        let source = GatedSource(["red": 55])
        let photos = index(source)
        source.close()
        let size = CGSize(width: 300, height: 300)
        photos.prefetchThumbnails(for: [source.record("red")], fitting: size)
        let stream = photos.images(for: source.record("red"), fitting: size)
        let reader = Task {
            var steps = 0
            for try await _ in stream { steps += 1 }
            return steps
        }
        reader.cancel()
        // The source is still held: this returns only because the cancelled caller left without the load,
        // and a cancelled loop ends without an error.
        #expect(try await reader.value == 0)
        source.open()
        _ = try await photos.thumbnail(for: source.record("red"), fitting: size)
        #expect(source.loads == 1)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPrefetchCancelledAloneStoresNothing() async throws {
        let source = GatedSource(["red": 60])
        let photos = index(source)
        source.close()
        let size = CGSize(width: 300, height: 300)
        var started = source.loadsStarted.makeAsyncIterator()
        photos.prefetchThumbnails(for: [source.record("red")], fitting: size)
        _ = await started.next()
        photos.cancelPrefetch(for: [source.record("red")], fitting: size)
        source.open()
        // The next caller loads again: the cancelled load kept nothing.
        _ = try await photos.thumbnail(for: source.record("red"), fitting: size)
        #expect(source.loads == 2)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPrefetchCancelledAtOnceIsNotJoinedByTheNextCaller() async throws {
        let names = (0..<40).map { "p\($0)" }
        let source = GatedSource(Dictionary(uniqueKeysWithValues: names.map { ($0, 60) }))
        let photos = index(source)
        let size = CGSize(width: 300, height: 300)
        source.close()
        let next = try names.map { name in
            let photo = source.record(name), key = try photos.pictures.key(photo, fitting: size)
            photos.prefetchThumbnails(for: [photo], fitting: size)
            photos.cancelPrefetch(for: [photo], fitting: size)
            return photos.pictures.join(photo, key: key)
        }
        // Closed until all have come: a cancelled load that comes late would find the next caller's picture stored.
        for _ in 0..<1000 where source.loads < names.count * 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(source.loads == names.count * 2)
        source.open()
        for ticket in next { _ = try await photos.pictures.wait(ticket).get() }
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPhotoThePersonStopsSharingIsNeverServedFromTheStore() async throws {
        let source = GatedSource(["red": 70, "blue": 80])
        let photos = index(source)
        let size = CGSize(width: 88, height: 88)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: size)
        source.reshare(.only(["blue"]))
        let error = await #expect(throws: PhotoIndexError.self) { try await photos.thumbnail(for: source.record("red"), fitting: size) }
        #expect(error?.code == "picture.missing")
        let streamed = await read(photos.images(for: source.record("red"), fitting: size))
        #expect(streamed.steps.isEmpty && streamed.error?.code == "picture.missing")
        // Shared again, it is loaded anew: the store forgot it.
        source.reshare(.all)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: size)
        #expect(source.loads == 2)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPictureThatArrivesAfterAccessWentIsNeitherGivenNorStored() async throws {
        let source = GatedSource(["red": 90])
        let photos = index(source)
        let size = CGSize(width: 88, height: 88)
        source.close()
        var started = source.loadsStarted.makeAsyncIterator()
        let stream = photos.images(for: source.record("red"), fitting: size)
        _ = await started.next()
        source.reshare(.only([]))
        source.open()
        let (steps, error) = await read(stream)
        #expect(steps.isEmpty && error?.code == "picture.missing")
        source.reshare(.all)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: size)
        #expect(source.loads == 2)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aWithheldLibraryGivesNoPictures() async throws {
        let source = GatedSource(["red": 1])
        source.reshare(.withheld(.access(.denied)))
        let error = await #expect(throws: PhotoIndexError.self) {
            try await index(source).thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        }
        #expect(error?.code == "picture.missing")
        #expect(source.loads == 0)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test(arguments: [CGSize.zero, CGSize(width: -10, height: 300), CGSize(width: 300, height: CGFloat.nan)])
    func aSizeOfNoPixelsIsARefusedArgument(_ size: CGSize) async throws {
        let source = GatedSource(["red": 1])
        let photos = index(source)
        let error = await #expect(throws: PhotoIndexError.self) { try await photos.thumbnail(for: source.record("red"), fitting: size) }
        #expect(error?.code == "picture.invalid_size" && error?.isRetryable == false)
        // The stream ends with the same error instead of ending empty.
        let streamed = await read(photos.images(for: source.record("red"), fitting: size))
        #expect(streamed.steps.isEmpty && streamed.error?.code == "picture.invalid_size")
        #expect(source.loads == 0)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aCancelledReaderEndsQuietlyThoughAFailureIsAlreadyWaiting() async throws {
        let source = GatedSource(["red": 1])
        let steps = index(source).images(for: source.record("red"), fitting: .zero)
        let reader = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var count = 0
            for try await _ in steps { count += 1 }
            return count
        }
        #expect(try await reader.value == 0)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPhotoOnlyInICloudEndsTheStreamWithAnErrorWorthRetrying() async throws {
        let source = GatedSource(["red": 1])
        source.failures.withLock { $0["red"] = .notOnDevice }
        let (steps, error) = await read(index(source).images(for: source.record("red"), fitting: CGSize(width: 300, height: 300)))
        #expect(steps.isEmpty)
        #expect(error?.code == "picture.not_on_device" && error?.isRetryable == true)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func theDegradedStepComesBeforeTheFailureThatEndsTheStream() async throws {
        let source = GatedSource(["red": 40])
        let photos = index(source)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        photos.memoryPolicy = .minimal
        source.failures.withLock { $0["red"] = .unreadable("Damaged.") }
        let (steps, error) = await read(photos.images(for: source.record("red"), fitting: CGSize(width: 300, height: 300)))
        #expect(steps.map(\.isDegraded) == [true])
        #expect(error?.code == "picture.unreadable" && error?.isRetryable == false)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPhotoItsSourceNoLongerHasEndsTheStreamAsGone() async throws {
        let source = GatedSource([:])
        let photo = PhotoRecord(
            id: "gone", source: "photos", contentSignature: "400x300", creationDate: nil, modificationDate: nil, location: nil, kind: .photo,
            isScreenshot: false, isFavorite: false, pixelWidth: 400, pixelHeight: 300, duration: .zero)
        let (steps, error) = await read(index(source).images(for: photo, fitting: CGSize(width: 300, height: 300)))
        #expect(steps.isEmpty && error?.code == "picture.missing" && error?.isRetryable == false)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPhotoShownOnceHasItsAverageColourUntilThePersonStopsSharingIt() async throws {
        let source = GatedSource(["red": 180, "blue": 20])
        let photos = index(source)
        #expect(photos.averageColor(of: source.record("red")) == nil)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        let color = try #require(photos.averageColor(of: source.record("red")))
        #expect(Int(((color.components?.first ?? 0) * 255).rounded()) == 180)
        // Until PoolKit has read the new selection, a synchronous read gives nothing.
        source.reshare(.only([]))
        #expect(photos.averageColor(of: source.record("red")) == nil)
        await #expect(throws: PhotoIndexError.self) { try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88)) }
        source.reshare(.all)
        _ = try? await photos.thumbnail(for: source.record("blue"), fitting: CGSize(width: 88, height: 88))
        #expect(photos.averageColor(of: source.record("red")) == nil)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func aPictureInMemoryIsGivenAtOnceWhileThePersonSharesThePhoto() async throws {
        let source = GatedSource(["red": 180])
        let photos = index(source)
        let red = source.record("red"), tile = CGSize(width: 300, height: 300)
        #expect(photos.cachedThumbnail(for: red, fitting: tile) == nil)
        _ = try await photos.thumbnail(for: red, fitting: tile)
        let cached = try #require(photos.cachedThumbnail(for: red, fitting: tile))
        #expect(cached.width == 300 && cached.height == 225)
        // Another size is another picture, and a size of no pixels has none.
        #expect(photos.cachedThumbnail(for: red, fitting: CGSize(width: 200, height: 200)) == nil)
        #expect(photos.cachedThumbnail(for: red, fitting: .zero) == nil)
        #expect(source.loads == 1)
        // Until PoolKit has read the new selection, a synchronous read gives nothing.
        source.reshare(.all)
        #expect(photos.cachedThumbnail(for: red, fitting: tile) == nil)
        _ = try await photos.thumbnail(for: red, fitting: tile)
        #expect(photos.cachedThumbnail(for: red, fitting: tile) != nil)
        photos.memoryPolicy = .minimal
        #expect(photos.cachedThumbnail(for: red, fitting: tile) == nil)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @MainActor @Test func aGridOnTheMainActorNeverReadsTheSourceThere() async throws {
        let source = GatedSource(["red": 10, "blue": 20])
        source.reshare(.only(["red", "blue"]))
        let photos = index(source)
        photos.prefetchThumbnails(for: [source.record("blue")], fitting: CGSize(width: 88, height: 88))
        for try await _ in photos.images(for: source.record("red"), fitting: CGSize(width: 300, height: 300)) { }
        _ = try await photos.thumbnail(for: source.record("blue"), fitting: CGSize(width: 88, height: 88))
        #expect(source.ranOnMain.withLock { $0 } == false)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func theSynchronousCallsNeverRunTheSourcesAccessCheck() async throws {
        let source = GatedSource(["red": 120])
        source.reshare(.only(["red"]))
        let photos = index(source)
        _ = try await photos.thumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        let before = source.accessChecks.withLock { $0 }
        #expect(photos.averageColor(of: source.record("red")) != nil)
        _ = photos.tinyThumbnail(of: source.record("red"))
        _ = photos.cachedThumbnail(for: source.record("red"), fitting: CGSize(width: 88, height: 88))
        #expect(source.accessChecks.withLock { $0 } == before)
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func theMemoryPolicyStopsPrefetching() async throws {
        let source = GatedSource(["red": 1, "blue": 2])
        let photos = index(source)
        let size = CGSize(width: 88, height: 88)
        var started = source.loadsStarted.makeAsyncIterator()
        photos.memoryPolicy = .conserving
        photos.prefetchThumbnails(for: [source.record("red")], fitting: size)
        photos.memoryPolicy = .normal
        photos.prefetchThumbnails(for: [source.record("blue")], fitting: size)
        _ = await started.next()
        _ = try await photos.thumbnail(for: source.record("blue"), fitting: size)
        #expect(source.loads == 1)
    }
}

private func solid(red: UInt8, width: Int, height: Int) -> CGImage? {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    context?.setFillColor(red: CGFloat(red) / 255, green: 0, blue: 0, alpha: 1)
    context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context?.makeImage()
}

private func red(of image: CGImage) -> UInt8 {
    var pixel = [UInt8](repeating: 0, count: 4)
    pixel.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    return pixel[0]
}

private func png(_ image: CGImage?) throws -> Data {
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(image), nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}
