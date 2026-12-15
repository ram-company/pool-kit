import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategories
@_spi(PoolCLI) import PoolCategoriesTesting
@_spi(PoolCLI) import PoolFaces
import PoolFacesTesting
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolPlaces
@_spi(PoolCLI) import PoolPlacesTesting
import PoolSearch
@_spi(PoolCLI) @testable import PoolSources
import PoolSourcesTesting
import Synchronization
import Testing

/// Each image's average colour as its vector, so a stored vector says which image it was made from.
struct ColorBackend: EmbeddingBackend {
    var imageSide: CGFloat { 64 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { Encoder() }

    func embed(text: String) async throws(ModelError) -> [Float] { [0, 0, 0] }

    struct Encoder: ImageEncoding {
        var batchSize: Int { 2 }

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] { images.map(Self.color) }

        static func color(_ image: CGImage) -> [Float]? {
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

/// Place names that are always installed, from a few places.
struct FixedPlaceNames: PlaceLookupLoading {
    let places: [Places.Place]

    var isInstalled: Bool { !places.isEmpty }

    func lookup() throws(ModelError) -> any PlaceLookup { FixedPlaceLookup(places) }
}

func image(red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
    ))
    context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
    return try #require(context.makeImage())
}

func record(_ id: String, date: Double, location: Coordinate? = nil) -> PhotoRecord {
    PhotoRecord(
        id: id, source: "memory", contentSignature: "1", creationDate: Date(timeIntervalSince1970: date),
        modificationDate: nil, location: location, kind: .photo, isScreenshot: false, isFavorite: false,
        pixelWidth: 16, pixelHeight: 12, duration: .zero,
    )
}

/// A source that notes in `read` when it is listed, and can fail its photo or album listing. With
/// `waitsFor`, its listing waits until that many listings have started, and notes whether they did;
/// a watchdog lets every waiter go after 2 s, so listings run one at a time fail instead of hanging.
struct ListingSource: AssetSource {
    final class Log: Sendable {
        let ids = Mutex<[String]>([])
        let metEveryone = Mutex<[Bool]>([])
        private let waiting = Mutex<[CheckedContinuation<Bool, Never>]>([])

        func arrive(waitingFor count: Int) async {
            let met = await withCheckedContinuation { continuation in
                let released = waiting.withLock { waiting in
                    guard ids.withLock({ $0.count }) >= count else {
                        waiting.append(continuation)
                        return [CheckedContinuation<Bool, Never>]()
                    }
                    defer { waiting = [] }
                    return waiting + [continuation]
                }
                for waiter in released { waiter.resume(returning: true) }
                if released.isEmpty {
                    Task { [self] in
                        try? await Task.sleep(for: .seconds(2))
                        for waiter in waiting.withLock({ waiting in defer { waiting = [] }; return waiting }) { waiter.resume(returning: false) }
                    }
                }
            }
            metEveryone.withLock { $0.append(met) }
        }
    }

    let id: String
    let read: Log
    var records: [PhotoRecord] = []
    var waitsFor: Int?
    var failure: SourceError?
    var albumFailure: SourceError?

    func requireAccess() throws(SourceError) { }

    func assets() async throws(SourceError) -> [PhotoRecord] {
        read.ids.withLock { $0.append(id) }
        if let waitsFor { await read.arrive(waitingFor: waitsFor) }
        if let failure { throw failure }
        return records
    }

    func albums() async throws(SourceError) -> [PhotoAlbum] {
        if let albumFailure { throw albumFailure }
        return []
    }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }
}

/// A pass over handed-in photos: what it gives the index for each photo and what it reports.
struct IndexerTests {
    let store = InMemoryIndexStore()
    let source: InMemoryAssetSource
    static let tbilisi = Places.Place(
        id: 611_717, name: "Tbilisi", names: ["Tbilisi"], region: "Tbilisi", countryCode: "GE", country: "Georgia",
        population: 1_049_498, coordinate: Coordinate(latitude: 41.69411, longitude: 44.83368),
    )

    init() throws {
        source = InMemoryAssetSource(
            records: [record("red", date: 3), record("green", date: 2), record("located", date: 1, location: Coordinate(latitude: 41.69, longitude: 44.80))],
            images: ["red": try image(red: 1, green: 0, blue: 0), "green": try image(red: 0, green: 1, blue: 0), "located": try image(red: 0, green: 0, blue: 1)],
        )
    }

    func indexer(places: [Places.Place] = [], text: some TextReading = FixedTextReader(text: "")) -> Indexer<ModelError> {
        Indexer(store: store, embedding: ColorBackend(), text: text, places: FixedPlaceNames(places: places))
    }

    @Test func aPassHandsTheIndexEachPhotosOwnVectorAndPlace() async throws {
        let indexer = indexer(places: [Self.tbilisi])
        let summary = try await indexer.update(sources: [source])
        #expect(summary.sync[source.id] == SyncSummary(inserted: 3, updated: 0, deleted: 0, total: 3))
        #expect((summary.embedded, summary.failed, summary.unavailable, summary.fromLocal, summary.fromRemote) == (3, 0, 0, 3, 0))
        #expect(store.photo(id: "red")?.vector == [1, 0, 0])
        #expect(store.photo(id: "green")?.vector == [0, 1, 0])
        #expect(store.photo(id: "located")?.vector == [0, 0, 1])
        #expect(store.photo(id: "located")?.place == .some(Self.tbilisi))
        #expect(indexer.status == .ready(summary.progress))

        let again = try await indexer.update(sources: [source])
        #expect(again.embedded == 0)
        #expect(again.encoders == 0)
    }

    /// A count below the least a pass can run with counts as that least: it never ends the process or leaves the pass
    /// waiting. With no iCloud fetch at once, every photo on the device is still embedded.
    @Test(.timeLimit(.minutes(1)), arguments: [[-1, 48, 3], [0, 48, 3], [16, -1, 3], [16, 0, 3], [16, 48, 0], [16, 48, -1]])
    func aPassRunsWithTheLeastItCanWhenACountIsBelowIt(counts: [Int]) async throws {
        var options = Indexer<ModelError>.Options()
        (options.localWorkers, options.remoteWorkers, options.encoders) = (counts[0], counts[1], counts[2])
        let summary = try await indexer().update(sources: [source], options: options)
        #expect((summary.embedded, summary.fromLocal, summary.unavailable) == (3, 3, 0))
    }

    /// As a pass: a job asked to do less than one thing at once does one at a time.
    @Test(.timeLimit(.minutes(1)), arguments: [-1, 0])
    func aJobAskedForLessThanOneAtOnceWorksOneAtATime(width: Int) async throws {
        var saved = [Int64]()
        let unreadable = try await indexer().runJob(
            width: width, batch: 2,
            page: { (after: Int64) throws(IndexError) in after == 0 ? ([(1, "a"), (2, "b"), (3, "c")], 3) : ([], nil) },
            work: { (item: String) -> Result<String, ModelError>? in .success(item) },
            save: { answers throws(IndexError) in saved += answers.map(\.rowID) })
        #expect(unreadable == 0 && saved.sorted() == [1, 2, 3])
    }

    /// A video whose every frame comes back without a usable vector is unreadable, not indexed with nothing to find it by;
    /// one with a usable frame keeps that frame.
    @Test func aVideoWithNoFrameAVectorCanBeMadeOfIsUnreadable() async throws {
        struct Clips: AssetSource {
            let id = "memory"
            let frame: CGImage, usable: CGImage
            func requireAccess() throws(SourceError) { }
            func assets() async throws(SourceError) -> [PhotoRecord] {
                ["broken", "half"].map { id in
                    var clip = record(id, date: 1)
                    (clip.kind, clip.duration) = (.video, .seconds(4))
                    return clip
                }
            }
            func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { frame }
            func videoFrames(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async -> [VideoFrame] {
                guard lane == .local else { return [] }
                return [VideoFrame(time: .seconds(1), image: frame), VideoFrame(time: .seconds(2), image: asset.id == "half" ? usable : frame)]
            }
        }
        struct NaNs: EmbeddingBackend, ImageEncoding {
            var imageSide: CGFloat { 64 }
            var batchSize: Int { 1 }
            func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { self }
            func embed(text: String) async throws(ModelError) -> [Float] { [0, 0, 0] }
            func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
                // Only a green picture has a usable vector.
                images.map { image in ColorBackend.Encoder.color(image).map { $0[1] > 0.5 ? $0 : [.nan, 0, 0] } }
            }
        }
        let clips = Clips(frame: try image(red: 1, green: 0, blue: 0), usable: try image(red: 0, green: 1, blue: 0))
        let indexer = Indexer<ModelError>(store: store, embedding: NaNs(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
        _ = try await indexer.update(sources: [clips])
        var frames = Indexer<ModelError>.Options()
        frames.job = .videoFrames(PhotoQuery())
        let summary = try await indexer.update(sources: [clips], options: frames)
        #expect((summary.embedded, summary.failed) == (1, 1))
        let broken = try #require(store.photo(id: "broken")), half = try #require(store.photo(id: "half"))
        #expect(broken.framesUnreadable && broken.frames == nil)
        #expect(!half.framesUnreadable && half.frames?.count == 1)
    }

    /// Work handed over by a caller already cancelled is cancelled too, and the caller gets nothing.
    @Test(.timeLimit(.minutes(1)))
    func workFromACallerCancelledBeforeItRanIsCancelled() async throws {
        let sawCancel = Mutex<Bool?>(nil)
        let caller = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await Indexer<ModelError>.unlessCancelled {
                // Long enough for any cancel to reach the work; a sleep that ends early says it did.
                let slept = (try? await Task.sleep(for: .seconds(5))) != nil
                sawCancel.withLock { $0 = !slept }
                return 1
            }
        }
        #expect(await caller.value == nil)
        while sawCancel.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sawCancel.withLock { $0 } == true)
    }

    @Test func aPhotoWithAVectorAndAFailureDoesNotHideAPendingOne() async throws {
        let pair = InMemoryAssetSource(
            records: [record("red", date: 2), record("green", date: 1)],
            images: ["red": try image(red: 1, green: 0, blue: 0), "green": try image(red: 0, green: 1, blue: 0)],
        )
        _ = try store.sync(pair.records, source: pair.id)
        let red = try #require(store.photo(id: "red")?.rowID)
        try store.saveEmbeddings([(red, [1, 0, 0])], failures: [(red, "earlier")])

        let summary = try await indexer().update(sources: [pair])
        #expect(summary.embedded == 1)
        #expect(store.photo(id: "green")?.vector == [0, 1, 0])
    }

    /// A vector an encoder returns with a value that is not a number is a failed embedding: nothing a search scores.
    @Test(arguments: [Float.nan, .infinity, -.infinity])
    func aVectorThatIsNotAllNumbersIsAFailedEmbedding(value: Float) async throws {
        struct Broken: EmbeddingBackend {
            let value: Float
            var imageSide: CGFloat { 64 }
            func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { Encoder(value: value) }
            func embed(text: String) async throws(ModelError) -> [Float] { [0, 0, 0] }
            struct Encoder: ImageEncoding {
                let value: Float
                var batchSize: Int { 2 }
                func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
                    images.map { image in ColorBackend.Encoder.color(image).map { $0[1] > 0.5 ? [0, value, 0] : $0 } }
                }
            }
        }
        let indexer = Indexer<ModelError>(store: store, embedding: Broken(value: value), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
        let summary = try await indexer.update(sources: [source])
        #expect((summary.embedded, summary.failed) == (2, 1))
        #expect(store.photo(id: "green")?.vector == nil)
        #expect(store.photo(id: "green")?.failure != nil)
        #expect(store.photo(id: "red")?.vector == [1, 0, 0])
    }

    @Test func aMissingImageIsStoredAsUnavailable() async throws {
        var source = source
        source.images["green"] = nil
        let summary = try await indexer().update(sources: [source])
        #expect((summary.embedded, summary.unavailable) == (2, 1))
        #expect(store.photo(id: "green")?.vector == nil)
        #expect(store.photo(id: "green")?.failure != nil)
    }

    @Test func aPhotoThatRunsOutOfTimeOnThisMacStaysPending() async throws {
        struct OutOfTime: AssetSource {
            let id = "memory"
            func requireAccess() throws(SourceError) { }
            func assets() async throws(SourceError) -> [PhotoRecord] { [record("slow", date: 1)] }
            func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .timedOut }
            func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage? { throw LoadTimedOut() }
        }
        let summary = try await indexer().update(sources: [OutOfTime()])
        #expect((summary.embedded, summary.unavailable) == (0, 1))
        #expect(store.photo(id: "slow")?.failure == nil)
    }

    @Test func aPassOverOneSourceLeavesAnotherSourcesPhotosPending() async throws {
        var blue = record("blue", date: 4)
        blue.source = "other"
        let other = InMemoryAssetSource(id: "other", records: [blue], images: ["blue": try image(red: 0, green: 0, blue: 1)])
        _ = try store.sync(other.records, source: other.id)

        let first = try await indexer().update(sources: [source])
        #expect((first.embedded, first.unavailable) == (3, 0))
        #expect(store.photo(id: "blue")?.failure == nil)

        let second = try await indexer().update(sources: [other])
        #expect(second.embedded == 1)
        #expect(store.photo(id: "blue")?.vector == [0, 0, 1])
    }

    @Test func aFolderThatDoesNotAnswerLeavesItsPhotosAsTheyAreAndThePassGoesOn() async throws {
        let folderID = AssetSources.folderIDPrefix + "/Users/me/Documents/Areas"
        var kept = record("/Users/me/Documents/Areas/a.jpg", date: 5)
        kept.source = folderID
        var waiting = record("/Users/me/Documents/Areas/b.jpg", date: 6)
        waiting.source = folderID
        _ = try store.sync([kept, waiting], source: folderID)
        try store.saveEmbeddings([(try #require(store.photo(id: kept.id)?.rowID), [1, 1, 1])], failures: [])
        let album = PhotoAlbum(id: "/Users/me/Documents/Areas/Trips", title: "Trips", kind: .folder, photoIDs: [kept.id])
        try store.syncAlbums([album], source: folderID, keepingPeople: false)
        let folder = InMemoryAssetSource(
            id: folderID, records: [], images: [waiting.id: try image(red: 1, green: 1, blue: 1)],
            failure: .notAnswering(path: "/Users/me/Documents/Areas"),
        )

        let summary = try await indexer().update(sources: [folder, source])
        #expect(summary.notAnswering == [folderID])
        #expect(summary.sync.keys.sorted() == [source.id])
        #expect(summary.embedded == 3)
        // Not listed, so not dropped; not loaded, so neither embedded nor stored as unavailable.
        #expect(store.photo(id: kept.id)?.vector == [1, 1, 1])
        #expect(store.photo(id: waiting.id)?.vector == nil)
        #expect(store.photo(id: waiting.id)?.failure == nil)
        #expect(store.albums(source: folderID) == [album])
    }

    /// A share can answer the photo listing and stall on the album listing, which opens the folder again.
    @Test func aFolderWhoseAlbumsDoNotAnswerKeepsEveryPhotoAsItWas() async throws {
        let folderID = AssetSources.folderIDPrefix + "/Volumes/Share/Photos"
        var photo = record("/Volumes/Share/Photos/a.jpg", date: 5)
        photo.source = folderID
        _ = try store.sync([photo], source: folderID)
        try store.saveEmbeddings([(try #require(store.photo(id: photo.id)?.rowID), [1, 1, 1])], failures: [])
        var edited = photo
        edited.contentSignature = "2"
        let folder = ListingSource(id: folderID, read: ListingSource.Log(), records: [edited], albumFailure: .notAnswering(path: "/Volumes/Share/Photos"))

        let summary = try await indexer().update(sources: [folder])
        #expect(summary.notAnswering == [folderID])
        #expect(store.photo(id: photo.id)?.record.contentSignature == "1")
        #expect(store.photo(id: photo.id)?.vector == [1, 1, 1])
    }

    @Test func aLibraryThatRefusesItsListingKeepsEveryPhoto() async throws {
        _ = try await indexer().update(sources: [source])
        let unavailable = SourceError.unreadable("The Photos library is not available now.")
        let refusing = ListingSource(id: source.id, read: ListingSource.Log(), failure: unavailable)

        await #expect(throws: IndexingError<ModelError>.source(unavailable)) { try await indexer().update(sources: [refusing]) }
        #expect(store.photo(id: "red")?.vector == [1, 0, 0])
        #expect(try store.photoIDs(source: source.id).count == 3)
    }

    @Test func foldersThatDoNotAnswerAreWaitedForTogether() async throws {
        let read = ListingSource.Log()
        let folders = (0..<3).map { index in
            ListingSource(
                id: AssetSources.folderIDPrefix + "/Users/me/Documents/\(index)", read: read,
                waitsFor: 3, failure: .notAnswering(path: "/Users/me/Documents/\(index)"),
            )
        }
        let summary = try await indexer().update(sources: folders + [source])
        // Every folder's listing was under way before any of them gave up.
        #expect(read.metEveryone.withLock { $0 } == [true, true, true])
        #expect(summary.notAnswering == folders.map(\.id))
        #expect(summary.embedded == 3)
    }

    @Test func foldersAreReadAfterTheOtherSources() async throws {
        let read = ListingSource.Log()
        let folder = ListingSource(id: AssetSources.folderIDPrefix + "/Volumes/Disk/Photos", read: read)
        let library = ListingSource(id: "photos", read: read)
        _ = try await indexer().update(sources: [folder, library])
        #expect(read.ids.withLock { $0 } == ["photos", folder.id])
    }

    @Test func aBackendFailureStopsThePassAsTheBackendsOwn() async throws {
        let indexer = Indexer(store: store, embedding: FailingBackend(), text: FixedTextReader(text: ""), places: FixedPlaceNames(places: []))
        let error = await #expect(throws: IndexingError<ModelError>.self) { try await indexer.update(sources: [source]) }
        #expect(error == .failed(.loadFailed("no model")))
    }

    @Test func textIsSavedFromTheReaderItIsHanded() async throws {
        let indexer = indexer(text: FixedTextReader { ColorBackend.Encoder.color($0) == [1, 0, 0] ? "menu" : "" })
        _ = try await indexer.update(sources: [source])
        let summary = try await indexer.readText(source: source, query: PhotoQuery())
        #expect((summary.read, summary.withText, summary.unreadable) == (3, 1, 0))
        #expect(store.photo(id: "red")?.text == .some("menu"))
        // Read, with no text in it.
        #expect(store.photo(id: "green")?.text == .some(nil))
    }

    /// A source whose `remote` photos load only with the network, as photos only in iCloud do; it records each load.
    final class CloudSource: AssetSource {
        let backing: InMemoryAssetSource
        let remote: Set<String>
        let loads = Mutex<[String]>([])

        init(backing: InMemoryAssetSource, remote: Set<String>) {
            self.backing = backing
            self.remote = remote
        }

        var id: String { backing.id }
        func requireAccess() throws(SourceError) { try backing.requireAccess() }
        func assets() async throws(SourceError) -> [PhotoRecord] { try await backing.assets() }
        func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
            try await backing.image(for: asset, longSide: longSide)
        }
        func jobImage(for asset: PhotoRecord, side: CGFloat, network: Bool) async -> CGImage? {
            guard network || !remote.contains(asset.id) else { return nil }
            loads.withLock { $0.append(asset.id) }
            return await backing.jobImage(for: asset, side: side, network: network)
        }
    }

    /// A job reads the photos on the device before it downloads one, whatever their order in the index.
    @Test func jobsReadThePhotosOnTheDeviceFirst() async throws {
        let cloud = CloudSource(backing: source, remote: ["red"])
        _ = try await indexer().update(sources: [cloud])
        let summary = try await indexer(text: FixedTextReader(text: "x")).readText(source: cloud, query: PhotoQuery())
        #expect(summary.read == 3 && summary.unreadable == 0)
        #expect(cloud.loads.withLock { $0 }.last == "red")
        let offline = CloudSource(backing: source, remote: ["green"])
        let local = try await indexer().readFaces(
            source: offline, query: PhotoQuery(), reader: FixedFaceReader { _ in [] }, width: 4, side: 64, network: false, pause: nil, heard: nil)
        #expect(local.read == 2 && local.unreadable == 1)
    }

    /// Once text is wanted, the face job reads it from the picture it loaded: each photo is loaded once for both.
    @Test func theFaceJobReadsUnreadTextFromTheSamePicture() async throws {
        let cloud = CloudSource(backing: source, remote: [])
        let indexer = indexer(text: FixedTextReader(text: "menu"))
        _ = try await indexer.update(sources: [cloud])
        try store.saveText([(try #require(store.photo(id: "green")?.rowID), "")])
        let (faces, textRead) = try await indexer.readFaces(
            source: cloud, query: PhotoQuery(), reader: FixedFaceReader { _ in [] }, width: 4, side: 64, network: true, pause: nil, heard: nil, alsoText: true,
            likely: nil)
        #expect(faces.read == 3 && textRead == 2)
        #expect(cloud.loads.withLock { $0 }.count == 3)
        #expect(try store.pendingText(PhotoQuery(), after: 0, limit: 10).isEmpty)
        #expect(store.photo(id: "red")?.text == .some("menu"))
    }

    /// Scored photos highest first; equal scores and photos with no score keep the order they came in, unscored last.
    @Test func theLikelyOrderPutsTheHighestScoreFirstAndUnscoredPhotosLast() {
        let rows = ["a", "b", "c", "d", "e"].enumerated().map { (rowID: Int64($0.offset), record: record($0.element, date: Double(10 - $0.offset))) }
        let scores: [String: Float] = ["b": 0.2, "c": 0.9, "e": 0.2]
        let order = Indexer<ModelError>.likelyFirst(rows) { scores[$0.id] }
        #expect(order.map(\.record.id) == ["c", "b", "e", "a", "d"])
    }

    /// Photos on the device first, newest first; then the downloads, most likely first, a photo with no vector last.
    @Test func downloadsGoMostLikelyFirstAfterThePhotosOnTheDevice() async throws {
        let cloud = CloudSource(backing: source, remote: ["green", "located"])
        _ = try await indexer().update(sources: [cloud])
        let scores: [String: Float] = ["green": 0.1, "located": 0.9]
        _ = try await indexer().readFaces(
            source: cloud, query: PhotoQuery(), reader: FixedFaceReader { _ in [] }, width: 1, side: 64, network: true, pause: nil, heard: nil,
            alsoText: false, likely: { _ in scores })
        #expect(cloud.loads.withLock { $0 } == ["red", "located", "green"])

        let unscored = CloudSource(backing: source, remote: ["red", "green", "located"])
        let text = try await indexer(text: FixedTextReader(text: "x")).readText(
            source: unscored, query: PhotoQuery(), width: 1, network: true, pause: nil, likely: { _ in ["located": 0.5] })
        #expect(text.summary.read == 3)
        // `located` is the only one scored; the others keep newest first after it.
        #expect(unscored.loads.withLock { $0 } == ["located", "red", "green"])
    }

    /// The text job on its own reads newest first.
    @Test func theTextJobReadsNewestFirst() async throws {
        let cloud = CloudSource(backing: source, remote: [])
        _ = try await indexer().update(sources: [cloud])
        _ = try await indexer(text: FixedTextReader(text: "x")).readText(source: cloud, query: PhotoQuery(), width: 1, network: false)
        #expect(cloud.loads.withLock { $0 } == ["red", "green", "located"])
    }

    @Test func theNewestCountEndsAmongUndatedPhotosLastAndCutsPagesThere() throws {
        var undated = [record("u1", date: 0), record("u2", date: 0)]
        for index in undated.indices { undated[index].creationDate = nil }
        _ = try store.sync([record("old", date: 1), record("new", date: 2)] + undated, source: "memory", position: nil)
        typealias Job = Indexer<ModelError>
        #expect(try Job.oldest(ofNewest: 5, in: PhotoQuery(), store) == nil)
        let oldest = try #require(try Job.oldest(ofNewest: 3, in: PhotoQuery(), store))
        let all = try store.stillsNewestFirst(PhotoQuery(), after: nil, limit: 10)
        let cut = Job.through(oldest, all)
        #expect(cut.rows.map(\.record.id) == ["new", "old", all[2].record.id] && cut.last == all[2].cursor)
        #expect(Job.through(oldest, Array(all.suffix(1))).last == nil)
        #expect(try Job.count(through: oldest, in: PhotoQuery()) { cursor throws(IndexError) in
            try store.stillsNewestFirst(PhotoQuery(), after: cursor, limit: 1)
        } == 3)
    }

    @Test func aTextJobOnTheDeviceAloneReadsTheNewestItIsGivenUpToTheLast() async throws {
        let cloud = CloudSource(backing: source, remote: [])
        _ = try await indexer().update(sources: [cloud])
        let scoped = try #require(Indexer<ModelError>.scope(PhotoQuery(), to: cloud))
        let oldest = try Indexer<ModelError>.oldest(ofNewest: 2, in: scoped, store)
        let summary = try await indexer(text: FixedTextReader(text: "x")).readText(
            source: cloud, query: PhotoQuery(), width: 1, network: false, pause: nil, through: oldest).summary
        #expect(summary.read == 2)
        #expect(cloud.loads.withLock { $0 } == ["red", "green"])
    }

    @Test func aMixedBatchKeepsEachPhotosOwnLabel() async throws {
        let food = CategoryLabel(category: "Food", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)
        let screen = CategoryLabel(category: "Screenshot", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)
        let head = FixedCategoryLabeler(answers: [[1]: food, [2]: screen])
        let (saved, screens) = try await Indexer<ModelError>.labelPhotos(
            [(1, true, [1]), (2, false, [1]), (3, false, [2]), (4, false, [3]), (5, true, [2]), (6, false, [1])], photoHead: head,
        )
        #expect(saved.map(\.rowID) == [2, 6])
        #expect(saved.allSatisfy { $0.label == food })
        #expect(screens.map(\.rowID) == [1, 3, 4, 5])
        let failing = FixedCategoryLabeler(failure: .unreadable("gone"))
        await #expect(throws: IndexingError<ModelError>.photoLabeler(.unreadable("gone"))) {
            try await Indexer<ModelError>.labelPhotos([(1, false, [1])], photoHead: failing)
        }
    }

    @Test func photosAfterAPageNoLabelerCanLabelStillGetTheirAlbum() async throws {
        let count = Indexer<ModelError>.categoryPage + 8
        var records = (0..<count).map { record("p\($0)", date: Double($0)) }
        for index in records.indices { records[index].isScreenshot = true }
        _ = try store.sync(records, source: "memory", position: nil)
        let rows = Dictionary(uniqueKeysWithValues: store.photos.map { ($0.record.id, $0.rowID) })
        // The first page's photos have a vector no labeler knows.
        let vectors = (0..<count).map { (rowID: rows["p\($0)"]!, vector: $0 < Indexer<ModelError>.categoryPage ? [Float(9)] : [1]) }
        try store.saveEmbeddings(vectors, failures: [])
        let food = CategoryLabel(category: "Food", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)
        let labelled = try await indexer().labelCategories(screenshots: FixedCategoryLabeler(answers: [[1]: food]), photoHead: nil)
        #expect(labelled == 8)
    }

    @Test func screenshotsAndPhotosTheHeadIsSureShowAScreenGoToTheAppsHead() {
        func label(_ category: String, inPool: Bool) -> CategoryLabel {
            CategoryLabel(category: category, inPool: inPool, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)
        }
        #expect(Indexer<ModelError>.photoHeadLabel(isScreenshot: true, label("Food", inPool: true)) == nil)
        #expect(Indexer<ModelError>.photoHeadLabel(isScreenshot: false, label("Screenshot", inPool: true)) == nil)
        #expect(Indexer<ModelError>.photoHeadLabel(isScreenshot: false, nil) == nil)
        #expect(Indexer<ModelError>.photoHeadLabel(isScreenshot: false, label("Screenshot", inPool: false))?.category == "Screenshot")
        #expect(Indexer<ModelError>.photoHeadLabel(isScreenshot: false, label("Food", inPool: true))?.category == "Food")
    }

    /// A Mac leaves four threads to the pool; a phone leaves two while it has the memory, and reads two at least.
    @Test func textReadsAsManyAtOnceAsThePlatformAllows() {
        let gigabyte: UInt64 = 1 << 30
        #expect(Indexer<ModelError>.textReaders(cores: 12, availableMemory: nil) == 8)
        #expect(Indexer<ModelError>.textReaders(cores: 6, availableMemory: nil) == 2)
        #expect(Indexer<ModelError>.textReaders(cores: 6, availableMemory: 3 * gigabyte) == 4)
        #expect(Indexer<ModelError>.textReaders(cores: 6, availableMemory: 600 << 20) == 3)
        #expect(Indexer<ModelError>.textReaders(cores: 6, availableMemory: 100 << 20) == 2)
    }

    @Test func passesPrefetchPagesAndClearWhenDone() async throws {
        final class PrefetchingSource: BatchAssetLookup {
            let backing: InMemoryAssetSource
            let prefetched = Mutex<[(kind: PrefetchKind, ids: [String])]>([])
            let cleared = Mutex(0)

            init(_ backing: InMemoryAssetSource) { self.backing = backing }
            var id: String { backing.id }
            func requireAccess() throws(SourceError) { try backing.requireAccess() }
            func assets() async throws(SourceError) -> [PhotoRecord] { try await backing.assets() }
            func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
                try await backing.image(for: asset, longSide: longSide)
            }
            func prefetchAssets(ids: [String], for kind: PrefetchKind) async {
                prefetched.withLock { $0.append((kind, ids)) }
            }
            func clearPrefetchedAssets() {
                cleared.withLock { $0 += 1 }
            }
        }

        let wrapped = PrefetchingSource(source)

        _ = try await indexer().update(sources: [wrapped])
        _ = try await indexer().readText(source: wrapped, query: PhotoQuery())

        let batches = wrapped.prefetched.withLock { $0 }
        #expect(batches.count == 2)
        #expect(batches[0].kind == PrefetchKind.indexing)
        #expect(Set(batches[0].ids) == ["red", "green", "located"])
        #expect(batches[1].kind == PrefetchKind.job)
        #expect(Set(batches[1].ids) == ["red", "green", "located"])
        #expect(wrapped.cleared.withLock { $0 } == 2)
    }
}

/// A backend whose model never loads.
struct FailingBackend: EmbeddingBackend {
    var imageSide: CGFloat { 64 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { throw .loadFailed("no model") }

    func embed(text: String) async throws(ModelError) -> [Float] { throw .loadFailed("no model") }
}
