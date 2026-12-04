import CoreGraphics
import Foundation
import PoolSources
import PoolSourcesTesting
import Testing

@Suite struct ThumbnailKeyTests {
    @Test func aKeyNamesThePhotoItsSourceAndTheVersionOfItsPixels() {
        let key = ThumbnailKey(record(id: "a", signature: "40x30@7"), pixelSide: 88, framing: .square)
        #expect(key == ThumbnailKey(source: "memory", photo: "a", contentVersion: "40x30@7", pixelSide: 88, framing: .square))
    }

    @Test func anEditAnotherSizeAnotherFramingAndAnotherSourceEachKeyApart() {
        let key = ThumbnailKey(record(id: "a", signature: "40x30"), pixelSide: 88, framing: .square)
        let others = [
            ThumbnailKey(record(id: "a", signature: "40x30@7"), pixelSide: 88, framing: .square),
            ThumbnailKey(record(id: "a", signature: "40x30"), pixelSide: 120, framing: .square),
            ThumbnailKey(record(id: "a", signature: "40x30"), pixelSide: 88, framing: .whole),
            ThumbnailKey(record(id: "a", source: "folder:/tmp", signature: "40x30"), pixelSide: 88, framing: .square),
        ]
        #expect(Set(others + [key]).count == 5)
    }
}

@Suite struct ThumbnailFramingTests {
    @Test(arguments: [
        (4032, 3024, 88, 88.0, 88.0), (3024, 4032, 88, 88.0, 88.0), (60, 4000, 88, 60.0, 60.0), (0, 0, 88, 0.0, 0.0),
    ])
    func aSquareIsTheSideOrThePhotosShortSideWhenThatIsSmaller(width: Int, height: Int, side: Int, wide: Double, tall: Double) {
        #expect(ThumbnailFraming.square.pixelSize(width: width, height: height, side: side) == CGSize(width: wide, height: tall))
    }

    @Test(arguments: [
        (4032, 3024, 88, 88.0, 66.0), (3024, 4032, 88, 66.0, 88.0), (40, 30, 88, 40.0, 30.0), (1179, 10000, 300, 35.0, 300.0),
        (10000, 3, 300, 300.0, 1.0),
    ])
    func aWholePictureHasItsLongSideAtTheSideAndIsNeverEnlarged(width: Int, height: Int, side: Int, wide: Double, tall: Double) {
        #expect(ThumbnailFraming.whole.pixelSize(width: width, height: height, side: side) == CGSize(width: wide, height: tall))
    }

    @Test(arguments: [
        (ThumbnailFraming.square, 4032, 3024, 88, 118.0), (.square, 3024, 4032, 88, 118.0), (.square, 60, 4000, 88, 4000.0),
        (.whole, 4032, 3024, 88, 88.0), (.whole, 40, 30, 88, 40.0), (.square, 0, 0, 88, 0.0),
    ])
    func aLoadAsksForEnoughToDrawTheFramingFrom(framing: ThumbnailFraming, width: Int, height: Int, side: Int, longSide: Double) {
        #expect(framing.loadLongSide(width: width, height: height, side: side) == CGFloat(longSide))
    }
}

@Suite struct InMemoryThumbnailStoreTests {
    @Test func whatIsInsertedIsReadFromMemoryAtOnce() async throws {
        let store = InMemoryThumbnailStore()
        let key = ThumbnailKey(record(id: "a"), pixelSide: 88)
        let image = try blankImage()
        #expect(store.cached(key) == nil)
        #expect(await store.thumbnail(for: key) == nil)
        store.insert(image, for: key)
        #expect(store.cached(key) === image)
        #expect(await store.thumbnail(for: key) === image)
    }

    @Test func aMinimalPolicyEmptiesMemoryAndKeepsWhatIsStored() async throws {
        let store = InMemoryThumbnailStore()
        let key = ThumbnailKey(record(id: "a"), pixelSide: 88)
        store.insert(try blankImage(), for: key)
        store.apply(.minimal)
        #expect(store.cached(key) == nil)
        #expect(await store.thumbnail(for: key) != nil)
        // Nothing goes back into memory until the policy lets it.
        #expect(store.cached(key) == nil)
        store.apply(.normal)
        #expect(await store.thumbnail(for: key) != nil)
        #expect(store.cached(key) != nil)
    }

    @Test func keepingOnlyTheSharedPhotosForgetsTheRestOfThatSource() async throws {
        let store = InMemoryThumbnailStore()
        let kept = ThumbnailKey(record(id: "a"), pixelSide: 88)
        let unshared = ThumbnailKey(record(id: "b"), pixelSide: 88)
        let elsewhere = ThumbnailKey(record(id: "b", source: "folder:/tmp"), pixelSide: 88)
        for key in [kept, unshared, elsewhere] { store.insert(try blankImage(), for: key) }
        await store.keepOnly(["a"], source: "memory")
        #expect(store.cached(kept) != nil)
        #expect(store.cached(unshared) == nil)
        #expect(await store.thumbnail(for: unshared) == nil)
        #expect(store.cached(elsewhere) != nil)
    }

    @Test func removingASourceLeavesTheOthersAndRemovingAllLeavesNothing() async throws {
        let store = InMemoryThumbnailStore()
        let photos = ThumbnailKey(record(id: "a"), pixelSide: 88)
        let folder = ThumbnailKey(record(id: "a", source: "folder:/tmp"), pixelSide: 88)
        for key in [photos, folder] { store.insert(try blankImage(), for: key) }
        await store.removeAll(source: "memory")
        #expect(await store.thumbnail(for: photos) == nil)
        #expect(await store.thumbnail(for: folder) != nil)
        await store.removeAll(source: nil)
        #expect(await store.thumbnail(for: folder) == nil)
    }
}

@Suite struct ImageLoadingTests {
    @Test func aFixedLoaderAnswersWithItsPicturesAndRecordsWhatWasAsked() async throws {
        let image = try blankImage()
        let loader = FixedImageLoader(images: ["a": image], data: ["a": Data([1, 2, 3])])
        let request = ImageRequest(size: CGSize(width: 88, height: 66), delivery: .quick)
        #expect(try await loader.image(for: record(id: "a"), request: request) === image)
        #expect(try await loader.data(for: record(id: "a"), request: ImageDataRequest(copy: .smallest(shortSide: 1024), allowsNetwork: true)) == Data([1, 2, 3]))
        await #expect(throws: ImageFailure.missing) { try await loader.image(for: record(id: "b"), request: request) }
        await #expect(throws: ImageFailure.missing) { try await loader.videoFile(for: record(id: "a"), allowsNetwork: false) }
        #expect(loader.calls == [
            .image("a", request), .data("a", ImageDataRequest(copy: .smallest(shortSide: 1024), allowsNetwork: true)), .image("b", request),
            .videoFile("a", allowsNetwork: false),
        ])
    }

    @Test func aFailingLoaderThrowsItsFailureFromEveryLoad() async throws {
        let loader = FixedImageLoader(images: ["a": try blankImage()], failure: .notOnDevice)
        await #expect(throws: ImageFailure.notOnDevice) { try await loader.image(for: record(id: "a"), request: ImageRequest(size: CGSize(width: 8, height: 8))) }
        await #expect(throws: ImageFailure.notOnDevice) { try await loader.data(for: record(id: "a"), request: ImageDataRequest()) }
    }

    @Test func aRequestIsSharpExactAndOffTheNetworkUnlessAsked() {
        let request = ImageRequest(size: CGSize(width: 300, height: 200))
        #expect(request.delivery == .sharp && request.resizesExactly && !request.allowsNetwork)
        #expect(ImageDataRequest() == ImageDataRequest(copy: .current, allowsNetwork: false))
    }

    @Test func preheatingReachesTheLoaderAndALoaderWithoutItIgnoresIt() {
        let loader = FixedImageLoader()
        let photos = [record(id: "a"), record(id: "b")]
        let request = ImageRequest(size: CGSize(width: 88, height: 88))
        loader.startPreheating(photos, request: request)
        loader.stopPreheating([photos[0]], request: request)
        loader.stopPreheating()
        #expect(loader.calls == [.startPreheating(["a", "b"], request), .stopPreheating(["a"], request), .stopAllPreheating])
        // The defaults: a loader or a source that prepares nothing still takes the calls.
        let plain = PicturesOnly()
        plain.startPreheating(photos, request: request)
        plain.stopPreheating(photos, request: request)
        plain.stopPreheating()
        let source = InMemoryAssetSource()
        source.startPreheating(photos, longSide: 88)
        source.stopPreheating(photos, longSide: 88)
        source.stopPreheating()
    }
}

/// The least a loader states.
private struct PicturesOnly: ImageLoading {
    func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage { throw .missing }
    func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data { throw .missing }
    func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL { throw .missing }
}

private func record(id: String, source: String = "memory", signature: String = "8x8") -> PhotoRecord {
    PhotoRecord(
        id: id, source: source, contentSignature: signature, creationDate: nil, modificationDate: nil, location: nil, kind: .photo,
        isScreenshot: false, isFavorite: false, pixelWidth: 8, pixelHeight: 8, duration: .zero,
    )
}
