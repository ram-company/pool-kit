import CoreGraphics
import Foundation
import PoolSources
@testable import PoolThumbnailsFile
import Testing

@Suite(.timeLimit(.minutes(1))) struct FileThumbnailStoreTests {
    @Test func aThumbnailComesBackFromTheFileAfterARelaunch() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 200), for: key("a"))
        await store.flush()
        let relaunched = FileThumbnailStore(directory: directory)
        #expect(relaunched.cached(key("a")) == nil)
        let image = try #require(await relaunched.thumbnail(for: key("a")))
        #expect(red(of: image) == 200 && image.width == 88 && image.height == 66)
        #expect(relaunched.cached(key("a")) != nil)
    }

    @Test func anEditedPhotoAnotherSizeOrAnotherFramingIsAMiss() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 10), for: key("a"))
        await store.flush()
        let relaunched = FileThumbnailStore(directory: directory)
        #expect(await relaunched.thumbnail(for: key("a", version: "88x66@9")) == nil)
        #expect(await relaunched.thumbnail(for: key("a", side: 44)) == nil)
        #expect(await relaunched.thumbnail(for: key("a", framing: .square)) == nil)
        #expect(await relaunched.thumbnail(for: key("a", source: "folder:/tmp")) == nil)
        #expect(await relaunched.thumbnail(for: key("a")) != nil)
    }

    @Test func anEditReplacesTheOldThumbnailInTheFile() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 10), for: key("a"))
        await store.flush()
        store.insert(try solid(red: 20), for: key("a", version: "88x66@9"))
        await store.flush()
        let relaunched = FileThumbnailStore(directory: directory)
        #expect(await relaunched.thumbnail(for: key("a")) == nil)
        #expect(try red(of: #require(await relaunched.thumbnail(for: key("a", version: "88x66@9")))) == 20)
        #expect(relaunched.usage.storedCount == 1)
    }

    @Test func anAppendCutShortIsDroppedAndTheOnesBeforeItStay() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 30), for: key("a"))
        await store.flush()
        store.insert(try solid(red: 40), for: key("b"))
        await store.flush()
        let file = directory.appending(path: "thumbnails.bin")
        let whole = try Data(contentsOf: file)
        // Every way the second record can be cut: in its header, and in its pixels.
        let second = try #require(store.state(for: key("b")))
        for cut in [Int(second.offset) + 10, Int(second.offset) + ThumbnailRecord.headerLength + 3, whole.count - 1] {
            try whole.prefix(cut).write(to: file)
            let relaunched = FileThumbnailStore(directory: directory)
            #expect(try red(of: #require(await relaunched.thumbnail(for: key("a")))) == 30)
            #expect(await relaunched.thumbnail(for: key("b")) == nil)
            relaunched.insert(try solid(red: 50), for: key("c"))
            await relaunched.flush()
            let again = FileThumbnailStore(directory: directory)
            #expect(try red(of: #require(await again.thumbnail(for: key("c")))) == 50)
            #expect(try red(of: #require(await again.thumbnail(for: key("a")))) == 30)
        }
    }

    @Test func pixelsThatNoLongerMatchTheirCheckAreNeverServed() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try noise(seed: 1), for: key("a"))
        await store.flush()
        let entry = try #require(store.state(for: key("a")))
        let file = directory.appending(path: "thumbnails.bin")
        var bytes = try Data(contentsOf: file)
        bytes[Int(entry.offset) + ThumbnailRecord.headerLength + 5] ^= 0xFF
        try bytes.write(to: file)
        #expect(await FileThumbnailStore(directory: directory).thumbnail(for: key("a")) == nil)
    }

    @Test func aLostIndexIsMadeAgainFromTheFile() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        for (index, id) in ["a", "b", "c"].enumerated() { store.insert(try solid(red: UInt8(60 + index)), for: key(id)) }
        await store.flush()
        try FileManager.default.removeItem(at: directory.appending(path: "thumbnails.index"))
        let relaunched = FileThumbnailStore(directory: directory)
        for (index, id) in ["a", "b", "c"].enumerated() {
            #expect(try red(of: #require(await relaunched.thumbnail(for: key(id)))) == UInt8(60 + index))
        }
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "thumbnails.index").path))
    }

    @Test func anIndexThatPointsAtAnotherPhotosRecordGivesAMissNotThatPicture() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 70), for: key("a"))
        store.insert(try solid(red: 80), for: key("b"))
        await store.flush()
        var contents = try #require(store.contents)
        let a = try #require(ThumbnailSlot(key("a"))), b = try #require(ThumbnailSlot(key("b")))
        let (first, second) = (try #require(contents.entries[a]), try #require(contents.entries[b]))
        contents.entries[a]?.offset = second.offset
        contents.entries[b]?.offset = first.offset
        try ThumbnailFile.index(of: contents).write(to: directory.appending(path: "thumbnails.index"))
        let relaunched = FileThumbnailStore(directory: directory)
        #expect(await relaunched.thumbnail(for: key("a")) == nil)
        #expect(await relaunched.thumbnail(for: key("b")) == nil)
    }

    @Test func anIndexLeftFromBeforeACompactionIsIgnored() async throws {
        let directory = try temporaryDirectory()
        let limits = FileThumbnailStore.Limits(diskBytes: 64 * 1024, minimumFreeBytes: 0)
        let store = FileThumbnailStore(directory: directory, limits: limits)
        store.insert(try noise(seed: 1, side: 44), for: key("old", side: 44))
        await store.flush()
        let staleIndex = try Data(contentsOf: directory.appending(path: "thumbnails.index"))
        let generation = try #require(store.contents?.generation)
        // Edited photos fill the file with replaced records until it is rewritten under a new generation.
        var latest = ["old": key("old", side: 44)]
        var seed: UInt64 = 2
        while store.contents?.generation == generation {
            try #require(seed < 100)
            let edited = key("p\(seed % 3)", version: "v\(seed)", side: 44)
            store.insert(try noise(seed: seed, side: 44), for: edited)
            latest[edited.photo] = edited
            await store.flush()
            seed += 1
        }
        // A kill between replacing the file and writing its index leaves the old index beside the new file.
        try staleIndex.write(to: directory.appending(path: "thumbnails.index"))
        let relaunched = FileThumbnailStore(directory: directory, limits: limits)
        for edited in latest.values {
            let image = try #require(await relaunched.thumbnail(for: edited))
            #expect(pixels(of: image) == pixels(of: try #require(store.cached(edited))))
        }
        #expect(relaunched.usage.diskBytes <= limits.diskBytes)
    }

    @Test func aFullFileKeepsTheSizeBeingWrittenThenTakesNoMoreOfIt() async throws {
        let directory = try temporaryDirectory()
        let limits = FileThumbnailStore.Limits(diskBytes: 64 * 1024, minimumFreeBytes: 0)
        let store = FileThumbnailStore(directory: directory, limits: limits)
        for seed in 0..<10 { store.insert(try noise(seed: UInt64(seed), side: 44), for: key("small\(seed)", side: 44)) }
        await store.flush()
        for seed in 0..<10 {
            store.insert(try noise(seed: UInt64(100 + seed)), for: key("p\(seed)"))
            await store.flush()
            #expect(store.usage.diskBytes <= limits.diskBytes)
        }
        let relaunched = FileThumbnailStore(directory: directory, limits: limits)
        // The other size went to make room; what is there stays rather than starting over.
        #expect(await relaunched.thumbnail(for: key("small0", side: 44)) == nil)
        #expect(await relaunched.thumbnail(for: key("p0")) != nil)
        #expect(await relaunched.thumbnail(for: key("p9")) == nil)
        // Room made by a removal is used again.
        await store.keepOnly([], source: "memory")
        store.insert(try noise(seed: 300), for: key("p9"))
        await store.flush()
        #expect(await FileThumbnailStore(directory: directory, limits: limits).thumbnail(for: key("p9")) != nil)
    }

    @Test func aFileAnotherProcessEmptiedTakesTheSizeThatFilledItAgain() async throws {
        let directory = try temporaryDirectory()
        let limits = FileThumbnailStore.Limits(diskBytes: 64 * 1024, minimumFreeBytes: 0)
        let store = FileThumbnailStore(directory: directory, limits: limits, fileCheckInterval: .zero)
        for seed in 0..<4 {
            store.insert(try noise(seed: UInt64(100 + seed)), for: key("p\(seed)"))
            await store.flush()
        }
        #expect(await FileThumbnailStore(directory: directory, limits: limits).thumbnail(for: key("p3")) == nil)
        await FileThumbnailStore(directory: directory, limits: limits).removeAll(source: nil)
        #expect(await store.thumbnail(for: key("p0")) == nil)
        store.insert(try noise(seed: 300), for: key("p3"))
        await store.flush()
        #expect(await FileThumbnailStore(directory: directory, limits: limits).thumbnail(for: key("p3")) != nil)
    }

    @Test func whatThePersonStoppedSharingIsForgottenAndOverwrittenInTheFile() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        let removed = try noise(seed: 7)
        store.insert(try noise(seed: 8), for: key("kept"))
        store.insert(removed, for: key("gone"))
        store.insert(try noise(seed: 9), for: key("gone", source: "folder:/tmp"))
        await store.flush()
        await store.keepOnly(["kept"], source: "memory")
        #expect(store.cached(key("gone")) == nil)
        #expect(await store.thumbnail(for: key("gone")) == nil)
        #expect(await store.thumbnail(for: key("gone", source: "folder:/tmp")) != nil)
        let file = try Data(contentsOf: directory.appending(path: "thumbnails.bin"))
        #expect(file.range(of: try #require(ThumbnailPixels.compressed(removed))) == nil)
        // Read again without the index, from the records alone.
        try FileManager.default.removeItem(at: directory.appending(path: "thumbnails.index"))
        let relaunched = FileThumbnailStore(directory: directory)
        #expect(await relaunched.thumbnail(for: key("gone")) == nil)
        #expect(await relaunched.thumbnail(for: key("kept")) != nil)
    }

    @Test func anEditedThenRemovedPhotoLeavesNoVersionInTheFile() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        let first = try noise(seed: 21), second = try noise(seed: 22)
        store.insert(first, for: key("a"))
        await store.flush()
        store.insert(second, for: key("a", version: "88x66@9"))
        await store.flush()
        await store.keepOnly([], source: "memory")
        let file = try Data(contentsOf: directory.appending(path: "thumbnails.bin"))
        for picture in [first, second] { #expect(file.range(of: try #require(ThumbnailPixels.compressed(picture))) == nil) }
        try FileManager.default.removeItem(at: directory.appending(path: "thumbnails.index"))
        let rebuilt = FileThumbnailStore(directory: directory)
        #expect(await rebuilt.thumbnail(for: key("a")) == nil)
        #expect(await rebuilt.thumbnail(for: key("a", version: "88x66@9")) == nil)
    }

    @Test func aRemovalThatCannotWriteIsHiddenThenErasedOnTheNextTry() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        let picture = try noise(seed: 31)
        store.insert(picture, for: key("a"))
        await store.flush()
        let file = directory.appending(path: "thumbnails.bin")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        await store.removeAll(source: "memory")
        #expect(await store.thumbnail(for: key("a")) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        store.insert(try solid(red: 1), for: key("b"))
        await store.flush()
        #expect(try Data(contentsOf: file).range(of: try #require(ThumbnailPixels.compressed(picture))) == nil)
        try FileManager.default.removeItem(at: directory.appending(path: "thumbnails.index"))
        #expect(await FileThumbnailStore(directory: directory).thumbnail(for: key("a")) == nil)
    }

    @Test func aRemovalInAnotherProcessReachesWhatThisOneHoldsInMemory() async throws {
        let directory = try temporaryDirectory()
        let reader = FileThumbnailStore(directory: directory, fileCheckInterval: .zero)
        let other = FileThumbnailStore(directory: directory)
        other.insert(try solid(red: 44), for: key("a"))
        other.insert(try solid(red: 45), for: key("a", source: "folder:/tmp"))
        await other.flush()
        #expect(await reader.thumbnail(for: key("a")) != nil)
        #expect(reader.cached(key("a")) != nil)
        await other.removeAll(source: "memory")
        #expect(await reader.thumbnail(for: key("a")) == nil)
        #expect(await reader.thumbnail(for: key("a", source: "folder:/tmp")) != nil)
    }

    @Test func removingASourceOrEverythingLeavesNothingOfIt() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 1), for: key("a"))
        store.insert(try solid(red: 2), for: key("a", source: "folder:/tmp"))
        await store.flush()
        await store.removeAll(source: "memory")
        #expect(await FileThumbnailStore(directory: directory).thumbnail(for: key("a")) == nil)
        #expect(await FileThumbnailStore(directory: directory).thumbnail(for: key("a", source: "folder:/tmp")) != nil)
        await store.removeAll(source: nil)
        #expect(store.cached(key("a", source: "folder:/tmp")) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "thumbnails.bin").path))
        store.insert(try solid(red: 3), for: key("b"))
        await store.flush()
        #expect(await FileThumbnailStore(directory: directory).thumbnail(for: key("b")) != nil)
    }

    @Test func twoStoresOnOneDirectoryEachKeepWhatTheOtherWrote() async throws {
        let directory = try temporaryDirectory()
        let app = FileThumbnailStore(directory: directory)
        let extensionStore = FileThumbnailStore(directory: directory)
        for round in 0..<5 {
            app.insert(try noise(seed: UInt64(round)), for: key("app\(round)"))
            await app.flush()
            extensionStore.insert(try noise(seed: UInt64(50 + round)), for: key("ext\(round)"))
            await extensionStore.flush()
        }
        let later = FileThumbnailStore(directory: directory)
        for round in 0..<5 {
            #expect(await later.thumbnail(for: key("app\(round)")).map(pixels) == app.cached(key("app\(round)")).map(pixels))
            #expect(await later.thumbnail(for: key("ext\(round)")).map(pixels) == extensionStore.cached(key("ext\(round)")).map(pixels))
        }
    }

    @Test func oneStorePerDirectoryWhateverThePathsSpelling() throws {
        let directory = try temporaryDirectory()
        let other = directory.appending(path: "x").appending(path: "..")
        #expect(FileThumbnailStore.shared(directory: directory) === FileThumbnailStore.shared(directory: other))
    }

    @Test func makingAStoreTouchesNothingOnDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "thumbnails-\(UUID().uuidString)")
        let store = FileThumbnailStore(directory: directory)
        store.apply(.conserving)
        #expect(store.cached(key("a")) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(await store.thumbnail(for: key("a")) == nil)
        await store.flush()
        await store.keepOnly([], source: "memory")
        await store.removeAll(source: nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func aFileThatCannotBeReadNowIsKeptForLater() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 33), for: key("a"))
        await store.flush()
        let file = directory.appending(path: "thumbnails.bin")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let locked = FileThumbnailStore(directory: directory)
        locked.insert(try solid(red: 34), for: key("b"))
        await locked.flush()
        #expect(await locked.thumbnail(for: key("a")) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try red(of: #require(await FileThumbnailStore(directory: directory).thumbnail(for: key("a")))) == 33)
    }

    @Test func aFileAnotherProcessReplacedIsNotServedFromTheOldOne() async throws {
        let directory = try temporaryDirectory()
        let reader = FileThumbnailStore(directory: directory, fileCheckInterval: .zero)
        let other = FileThumbnailStore(directory: directory)
        other.insert(try solid(red: 44), for: key("a"))
        await other.flush()
        reader.apply(.minimal)
        #expect(await reader.thumbnail(for: key("a")) != nil)
        await other.removeAll(source: nil)
        #expect(await reader.thumbnail(for: key("a")) == nil)
    }

    @Test func nothingIsWrittenWhileTheDeviceIsShortOfSpace() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory, freeBytes: { _ in 1024 })
        store.insert(try solid(red: 90), for: key("a"))
        await store.flush()
        #expect(store.cached(key("a")) != nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "thumbnails.bin").path))
    }

    @Test func aThumbnailLargerThanTheFilesSideStaysInMemoryOnly() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 5, width: 300, height: 200), for: key("a", side: 300))
        await store.flush()
        #expect(store.cached(key("a", side: 300)) != nil)
        #expect(await FileThumbnailStore(directory: directory).thumbnail(for: key("a", side: 300)) == nil)
    }

    @Test func aThumbnailWaitingToBeWrittenIsReadBeforeItIs() async throws {
        let store = FileThumbnailStore(directory: try temporaryDirectory(), limits: FileThumbnailStore.Limits(minimumFreeBytes: 0))
        store.apply(.minimal)
        store.insert(try solid(red: 12), for: key("a"))
        #expect(try red(of: #require(await store.thumbnail(for: key("a")))) == 12)
        await store.flush()
        #expect(try red(of: #require(await store.thumbnail(for: key("a")))) == 12)
        await store.keepOnly([], source: "memory")
        store.insert(try solid(red: 13), for: key("b"))
        await store.removeAll(source: "memory")
        #expect(await store.thumbnail(for: key("b")) == nil)
    }

    @Test func memoryIsBoundedByDecodedBytesAndThePolicyOnlyFrees() async throws {
        let oneImage = 88 * 66 * 4
        let store = FileThumbnailStore(
            directory: try temporaryDirectory(), limits: FileThumbnailStore.Limits(memoryBytes: oneImage * 10, minimumFreeBytes: 0))
        for index in 0..<30 { store.insert(try solid(red: UInt8(index)), for: key("p\(index)")) }
        await store.flush()
        #expect(store.usage.memoryBytes <= oneImage * 10)
        #expect(store.cached(key("p29")) != nil && store.cached(key("p0")) == nil)
        store.apply(.conserving)
        #expect(store.usage.memoryBytes <= oneImage * 10 / 4)
        store.apply(.minimal)
        #expect(store.usage.memoryBytes == 0)
        store.insert(try solid(red: 1), for: key("late"))
        await store.flush()
        #expect(store.cached(key("late")) == nil)
        store.apply(.normal)
        #expect(await store.thumbnail(for: key("late")) != nil)
        #expect(store.cached(key("late")) != nil)
    }
}

@Suite struct RecentlyUsedTests {
    @Test func aReadMakesAnEntryTheLastToGo() {
        var cache = RecentlyUsed<String, Int>()
        for (index, name) in ["a", "b", "c"].enumerated() { cache.put(index, for: name, cost: 10) }
        #expect(cache.touch("a") == 0)
        #expect(cache.trim(toCost: 20) == [1])
        #expect(cache.totalCost == 20 && cache.touch("b") == nil)
        #expect(cache.put(5, for: "a", cost: 4) == 0)
        #expect(cache.totalCost == 14)
        #expect(cache.removeAll { $0 == "c" } == [2])
        #expect(cache.count == 1 && cache.totalCost == 4)
    }
}

extension FileThumbnailStore {
    var contents: ThumbnailContents? { indexedContents }

    func state(for key: ThumbnailKey) -> ThumbnailEntry? {
        ThumbnailSlot(key).flatMap { indexedContents.entries[$0] }
    }
}

private func key(
    _ photo: String, source: String = "memory", version: String = "88x66", side: Int = 88, framing: ThumbnailFraming = .whole,
) -> ThumbnailKey {
    ThumbnailKey(source: source, photo: photo, contentVersion: version, pixelSide: side, framing: framing)
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "thumbnails-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

private func image(width: Int, height: Int, fill: (inout [UInt8]) -> Void) throws -> CGImage {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    fill(&bytes)
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
    return try #require(CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
        bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
}

/// One colour all over, so its red channel names it.
private func solid(red: UInt8, width: Int = 88, height: Int = 66) throws -> CGImage {
    try image(width: width, height: height) { bytes in
        for pixel in stride(from: 0, to: bytes.count, by: 4) { (bytes[pixel], bytes[pixel + 1], bytes[pixel + 2]) = (0, 0, red) }
    }
}

/// Pixels that barely compress, so each thumbnail fills its share of the file.
private func noise(seed: UInt64, side: Int = 88) throws -> CGImage {
    var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    return try image(width: side, height: side * 3 / 4) { bytes in
        for pixel in stride(from: 0, to: bytes.count, by: 4) {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            (bytes[pixel], bytes[pixel + 1], bytes[pixel + 2]) = (UInt8(truncatingIfNeeded: state), UInt8(truncatingIfNeeded: state >> 8), UInt8(truncatingIfNeeded: state >> 16))
        }
    }
}

private func pixels(of image: CGImage) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    bytes.withUnsafeMutableBytes { buffer in
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: space, bitmapInfo: bitmapInfo) else { return }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return bytes
}

private func red(of image: CGImage) -> UInt8 {
    pixels(of: image)[2]
}

@Suite(.timeLimit(.minutes(1))) struct AverageColorTests {
    @Test func eachStoredPhotoKeepsItsAverageColourAcrossARelaunchAndAnIndexMadeAgain() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 200), for: key("a"))
        await store.flush()
        let photo = record("a")
        #expect(try components(of: #require(store.averageColor(of: photo))) == [200, 0, 0])
        let relaunched = FileThumbnailStore(directory: directory)
        _ = await relaunched.thumbnail(for: key("other"))
        #expect(try components(of: #require(relaunched.averageColor(of: photo))) == [200, 0, 0])
        try FileManager.default.removeItem(at: directory.appending(path: "thumbnails.index"))
        let rebuilt = FileThumbnailStore(directory: directory)
        _ = await rebuilt.thumbnail(for: key("other"))
        #expect(rebuilt.averageColor(of: photo) != nil)
    }

    @Test func anEditedOrRemovedPhotoHasNoColour() async throws {
        let store = FileThumbnailStore(directory: try temporaryDirectory())
        store.insert(try solid(red: 90), for: key("a"))
        await store.flush()
        var edited = record("a")
        edited.contentSignature = "88x66@9"
        #expect(store.averageColor(of: edited) == nil)
        await store.keepOnly([], source: "memory")
        #expect(store.averageColor(of: record("a")) == nil)
    }
}

private func record(_ id: String) -> PhotoRecord {
    PhotoRecord(
        id: id, source: "memory", contentSignature: "88x66", creationDate: nil, modificationDate: nil, location: nil, kind: .photo,
        isScreenshot: false, isFavorite: false, pixelWidth: 88, pixelHeight: 66, duration: .zero)
}

private func components(of color: CGColor) -> [Int] {
    (color.components ?? []).prefix(3).map { Int(($0 * 255).rounded()) }
}

@Suite(.timeLimit(.minutes(1))) struct TinyThumbnailTests {
    private let limits = FileThumbnailStore.Limits(minimumFreeBytes: 0, tinyThumbnails: true)

    @Test func theTableIsOffUnlessTheLimitsTurnItOn() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory)
        store.insert(try solid(red: 200), for: key("a"))
        await store.flush()
        #expect(store.tinyThumbnail(of: record("a")) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "tiny.bin").path))
    }

    @Test func aStoredPhotoHasASquareThatSurvivesARelaunch() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory, limits: limits)
        store.insert(try solid(red: 200), for: key("a"))
        await store.flush()
        let square = try #require(store.tinyThumbnail(of: record("a")))
        #expect(square.width == 48 && square.height == 48 && abs(Int(red(of: square)) - 200) <= 8)
        let relaunched = FileThumbnailStore(directory: directory, limits: limits)
        _ = await relaunched.thumbnail(for: key("other"))
        #expect(try abs(Int(red(of: #require(relaunched.tinyThumbnail(of: record("a"))))) - 200) <= 8)
        var edited = record("a")
        edited.contentSignature = "88x66@9"
        #expect(relaunched.tinyThumbnail(of: edited) == nil)
    }

    @Test func aPhotoThePersonStopsSharingLeavesTheTable() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory, limits: limits)
        store.insert(try solid(red: 50), for: key("a"))
        store.insert(try solid(red: 60), for: key("b"))
        await store.flush()
        await store.keepOnly(["b"], source: "memory")
        #expect(store.tinyThumbnail(of: record("a")) == nil)
        let relaunched = FileThumbnailStore(directory: directory, limits: limits)
        _ = await relaunched.thumbnail(for: key("other"))
        #expect(relaunched.tinyThumbnail(of: record("a")) == nil)
        #expect(relaunched.tinyThumbnail(of: record("b")) != nil)
    }

    @Test func twoStoresOnOneDirectoryNeverGiveTwoPhotosOneSlot() async throws {
        let directory = try temporaryDirectory()
        let app = FileThumbnailStore(directory: directory, limits: limits)
        let other = FileThumbnailStore(directory: directory, limits: limits)
        for round in 0..<4 {
            app.insert(try solid(red: UInt8(20 + round)), for: key("app\(round)"))
            await app.flush()
            other.insert(try solid(red: UInt8(120 + round)), for: key("other\(round)"))
            await other.flush()
        }
        let later = FileThumbnailStore(directory: directory, limits: limits)
        _ = await later.thumbnail(for: key("none"))
        for round in 0..<4 {
            #expect(try abs(Int(red(of: #require(later.tinyThumbnail(of: record("app\(round)"))))) - (20 + round)) <= 8)
            #expect(try abs(Int(red(of: #require(later.tinyThumbnail(of: record("other\(round)"))))) - (120 + round)) <= 8)
        }
    }

    @Test func theTableWritesNothingWhileTheDeviceIsShortOfSpace() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory, limits: FileThumbnailStore.Limits(tinyThumbnails: true), freeBytes: { _ in 1024 })
        store.insert(try solid(red: 70), for: key("a"))
        await store.flush()
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "tiny.bin").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "tiny.journal").path))
    }

    @Test func aThumbnailStoredBeforeTheTableWasOnGetsItsSquareWhenRead() async throws {
        let directory = try temporaryDirectory()
        let before = FileThumbnailStore(directory: directory)
        before.insert(try solid(red: 90), for: key("a"))
        await before.flush()
        let after = FileThumbnailStore(directory: directory, limits: limits)
        #expect(await after.thumbnail(for: key("a")) != nil)
        await after.flush()
        #expect(try abs(Int(red(of: #require(after.tinyThumbnail(of: record("a"))))) - 90) <= 8)
    }

    @Test func anEditAnotherProcessWroteIsNeverTakenForTheOldVersion() async throws {
        let directory = try temporaryDirectory()
        let app = FileThumbnailStore(directory: directory, limits: limits)
        let other = FileThumbnailStore(directory: directory, limits: limits)
        app.insert(try solid(red: 30), for: key("a"))
        await app.flush()
        #expect(app.tinyThumbnail(of: record("a")) != nil)
        other.insert(try solid(red: 200), for: key("a", version: "88x66@9"))
        await other.flush()
        #expect(app.tinyThumbnail(of: record("a")) == nil)
    }

    @Test func reopeningTheTableDoesNotGrowIt() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory, limits: limits)
        store.insert(try solid(red: 30), for: key("a"))
        await store.flush()
        let table = directory.appending(path: "tiny.bin").path
        let size = try #require(FileManager.default.attributesOfItem(atPath: table)[.size] as? Int)
        for _ in 0..<3 {
            let reopened = FileThumbnailStore(directory: directory, limits: limits)
            reopened.insert(try solid(red: 31), for: key("b"))
            await reopened.flush()
        }
        #expect(try #require(FileManager.default.attributesOfItem(atPath: table)[.size] as? Int) == size)
    }

    @Test func aJournalRecordCutShortIsDropped() async throws {
        let directory = try temporaryDirectory()
        let store = FileThumbnailStore(directory: directory, limits: limits)
        store.insert(try solid(red: 70), for: key("a"))
        await store.flush()
        let journal = directory.appending(path: "tiny.journal")
        let handle = try FileHandle(forWritingTo: journal)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 7, count: 13))
        try handle.close()
        let relaunched = FileThumbnailStore(directory: directory, limits: limits)
        relaunched.insert(try solid(red: 80), for: key("b"))
        await relaunched.flush()
        let again = FileThumbnailStore(directory: directory, limits: limits)
        _ = await again.thumbnail(for: key("none"))
        #expect(try abs(Int(red(of: #require(again.tinyThumbnail(of: record("a"))))) - 70) <= 8)
        #expect(try abs(Int(red(of: #require(again.tinyThumbnail(of: record("b"))))) - 80) <= 8)
    }
}
