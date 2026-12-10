import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolFaceGrouping
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// What a watch's handler was given, call by call.
private final class Deliveries: Sendable {
    private let calls = Mutex<[[String]]>([])

    var all: [[String]] { calls.withLock { $0 } }
    var photos: [String] { all.flatMap(\.self) }

    func record(_ matches: [WatchMatch]) { calls.withLock { $0.append(matches.map(\.photo.id)) } }
}

/// The colour backend, counting the texts it embeds.
private final class CountingTexts: EmbeddingBackend {
    let texts = Mutex(0)
    let base = ColorBackend()

    var imageSide: CGFloat { base.imageSide }
    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { try await base.imageEncoder(units) }

    func embed(text: String) async throws(ModelError) -> [Float] {
        texts.withLock { $0 += 1 }
        return try await base.embed(text: text)
    }
}

/// A text reader that holds every read until released.
private struct HeldTextReader: TextReading {
    let reads: SlowBackend.Batches

    var shortSide: CGFloat { 16 }

    func text(in image: CGImage) async -> String? {
        await reads.start()
        return "text"
    }
}

/// A face reader that holds every read until released and finds no faces.
private struct HeldFaceReader: FaceReading {
    let reads: SlowBackend.Batches

    var source: String { "held" }
    var revision: String { "1" }

    func faces(in image: CGImage) async throws(FaceModelError) -> [FoundFace] {
        await reads.start()
        return []
    }
}

/// The time limit turns a pass that never ends into a failure, not a hang.
@Suite(.timeLimit(.minutes(1))) struct WatchTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-watch-\(UUID().uuidString)")

    /// Two red photos and a green one that were in the library before any watch, and a red and a blue one added an hour from now.
    private func library() throws -> SharingSource {
        let photos: [(id: String, color: (CGFloat, CGFloat, CGFloat), added: Date?)] = [
            ("old-red", (1, 0, 0), nil), ("old-green", (0, 1, 0), nil), ("old-red-2", (1, 0, 0), Date(timeIntervalSince1970: 0)),
            ("new-red", (1, 0, 0), Date().addingTimeInterval(3_600)), ("new-blue", (0, 0, 1), Date().addingTimeInterval(3_600)),
        ]
        var images = [String: CGImage]()
        let records = try photos.enumerated().map { n, photo in
            images[photo.id] = try #require(Colours.image(photo.color))
            return PhotoRecord(
                id: photo.id, source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(n) * 86_400),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12,
                duration: .zero, addedDate: photo.added)
        }
        let library = SharingSource(records: records, images: images)
        library.share(.only(["old-red", "old-green", "old-red-2"]))
        return library
    }

    private func config(_ library: SharingSource) -> PoolConfig {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        return config
    }

    @Test func aNewPhotoThatMatchesReachesTheHandlerOnceAndPhotosFromBeforeTheWatchNever() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        let heard = Deliveries()
        try photos.watch("reds", for: "red") { heard.record($0) }
        try await photos.index()
        #expect(heard.all.isEmpty)

        library.share(.all)
        try await photos.index()
        #expect(heard.all == [["new-red"]])
        // The handler read them: nothing is left unread, and another pass delivers nothing again.
        #expect(try await photos.unreadMatches(for: "reds").isEmpty)
        try await photos.index()
        #expect(heard.all == [["new-red"]])
    }

    @Test func withoutAHandlerMatchesWaitInTheInboxUntilMarkedRead() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        try photos.watch("reds", for: "red")
        try photos.watch("blues", for: "blue", sensitivity: .minimumScore(1.5))
        try await photos.index()
        library.share(.all)
        try await photos.index()
        let unread = try await photos.unreadMatches(for: "reds")
        #expect(unread.map(\.photo.id) == ["new-red"])
        #expect(unread.first?.watch == "reds" && unread.first.map { $0.score > 0.99 } == true)
        // No cosine reaches 1.5: an app's own bar is taken as given.
        #expect(try await photos.unreadMatches(for: "blues").isEmpty)
        try await photos.markRead(unread)
        #expect(try await photos.unreadMatches(for: "reds").isEmpty)
    }

    @Test func callersWaitingOnOnePassGetEachMatchDeliveredOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        library.share(.all)
        let photos = PhotoIndex(config: config(library))
        let heard = Deliveries()
        try photos.watch("reds", for: "red") { heard.record($0) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { _ = try await photos.index() } }
            try await group.waitForAll()
        }
        #expect(heard.photos == ["new-red"])
    }

    @Test func aMatchWhosePhotoLeftTheSelectionIsNeitherInTheInboxNorDelivered() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        try photos.watch("reds", for: "red")
        try await photos.index()
        library.share(.all)
        try await photos.index()
        #expect(try await photos.unreadMatches(for: "reds").map(\.photo.id) == ["new-red"])
        library.share(.only(["old-red", "old-green", "old-red-2", "new-blue"]))
        #expect(try await photos.unreadMatches(for: "reds").isEmpty)
        // Back in the selection, it is a photo the index has not seen: still new, so it is found again.
        library.share(.all)
        try await photos.index()
        #expect(try await photos.unreadMatches(for: "reds").map(\.photo.id) == ["new-red"])
    }

    /// No added date, as on iOS 18 to 25 and in folders: taken yesterday, the first two before the first index, the
    /// third saved after the watch began.
    @Test func aPhotoWithoutAnAddedDateMatchesWhenTheIndexFirstStoresItAfterTheWatchBegan() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let yesterday = Date().addingTimeInterval(-86_400)
        var images = [String: CGImage]()
        let records = try ["red-before", "green-before", "red-saved-today"].map { id in
            images[id] = try #require(Colours.image(id.hasPrefix("green") ? (0, 1, 0) : (1, 0, 0)))
            return PhotoRecord(
                id: id, source: "photos", contentSignature: "16x12", creationDate: yesterday, modificationDate: nil, location: nil,
                kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12, duration: .zero, addedDate: nil)
        }
        let library = SharingSource(records: records, images: images)
        library.share(.only(["red-before", "green-before"]))
        let photos = PhotoIndex(config: config(library))
        try photos.watch("reds", for: "red")
        try await photos.index()
        #expect(try await photos.unreadMatches(for: "reds").isEmpty)
        library.share(.all)
        try await photos.index()
        #expect(try await photos.unreadMatches(for: "reds").map(\.photo.id) == ["red-saved-today"])
    }

    @Test func aRemovedWatchLosesItsInboxAndHandler() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        let heard = Deliveries()
        try photos.watch("reds", for: "red") { heard.record($0) }
        try await photos.index()
        try await photos.removeWatch("reds")
        library.share(.all)
        try await photos.index()
        #expect(heard.all.isEmpty)
        #expect(try await photos.unreadMatches(for: "reds").isEmpty)
    }

    @Test func aRemovalWhileAPassHoldsTheIndexIsRefusedAndTheWatchGoesOnUntilARemovalSucceeds() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        try photos.watch("reds", for: "red")
        try await photos.index()

        library.share(.all)
        let batches = SlowBackend.Batches(held: true)
        var heldConfig = config(library)
        heldConfig.makeEmbedding = { _ in SlowBackend(delay: .zero, batches: batches) }
        let pass = Task { try await PhotoIndex(config: heldConfig).index() }
        await batches.firstStarted()
        let error = await #expect(throws: PhotoIndexError.self) { try await photos.removeWatch("reds") }
        guard case .index(.indexerRunning) = error else { Issue.record("refused with \(String(describing: error))"); return }
        #expect(error?.isRetryable == true)
        batches.release()
        _ = try await pass.value
        #expect(photos.watches.registered.map(\.id) == ["reds"])
        #expect(try config(library).openIndex("", InMemoryPeopleStore(), .reading).watches().map(\.id) == ["reds"])

        try await photos.removeWatch("reds")
        let stored = try config(library).openIndex("", InMemoryPeopleStore(), .reading)
        #expect(try stored.watches().isEmpty)
        #expect(try stored.watchMatches("reds", unreadOnly: false).isEmpty)
        #expect(photos.watches.registered.isEmpty)
    }

    @Test func aReadMarkMadeWhileAPassHoldsTheIndexCountsAtOnceAndThatPassSavesIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        try photos.watch("reds", for: "red")
        try await photos.index()
        library.share(.only(["old-red", "old-green", "old-red-2", "new-red"]))
        try await photos.index()
        let unread = try await photos.unreadMatches(for: "reds")
        #expect(unread.map(\.photo.id) == ["new-red"])

        // Another caller's pass holds the index while the app marks the match read.
        library.share(.all)
        let batches = SlowBackend.Batches(held: true)
        var heldConfig = config(library)
        heldConfig.makeEmbedding = { _ in SlowBackend(delay: .zero, batches: batches) }
        let pass = Task { try await PhotoIndex(config: heldConfig).index() }
        await batches.firstStarted()
        try await photos.markRead(unread)
        #expect(try await photos.unreadMatches(for: "reds").allSatisfy { $0.photo.id != "new-red" })
        batches.release()
        _ = try await pass.value
        let stored = try config(library).openIndex("", InMemoryPeopleStore(), .reading)
        #expect(try stored.watchMatches("reds", unreadOnly: true).allSatisfy { $0.photo.id != "new-red" })
    }

    @Test func aPassWithNothingWaitingOrPausedByPowerEmbedsNoWatchText() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let backend = CountingTexts()
        let paused = Mutex(false)
        var config = config(library)
        config.makeEmbedding = { _ in backend }
        config.power = .custom { _ in paused.withLock { $0 } ? .pause : .run }
        let photos = PhotoIndex(config: config)
        try photos.watch("reds", for: "red")
        try await photos.index()
        try await photos.index()
        #expect(backend.texts.withLock { $0 } == 0)

        paused.withLock { $0 = true }
        library.share(.all)
        try await photos.index()
        #expect(backend.texts.withLock { $0 } == 0)
        paused.withLock { $0 = false }
        try await photos.index()
        #expect(try await photos.unreadMatches(for: "reds").map(\.photo.id) == ["new-red"])
    }

    @Test func aReadMarkMadeWhileTheTextJobHoldsTheIndexIsSavedByThatJob() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        library.share(.all)
        let reads = SlowBackend.Batches(held: true)
        var config = config(library)
        config.textReader = HeldTextReader(reads: reads)
        let photos = PhotoIndex(config: config)
        try photos.watch("reds", for: "red")
        try await photos.index()
        let unread = try await photos.unreadMatches(for: "reds")
        #expect(unread.map(\.photo.id) == ["new-red"])

        let job = Task { try await photos.readText() }
        await reads.firstStarted()
        try await photos.markRead(unread)
        reads.release()
        _ = try await job.value
        let stored = try config.openIndex("", InMemoryPeopleStore(), .reading)
        #expect(try stored.watchMatches("reds", unreadOnly: true).isEmpty)
    }

    @Test func aReadMarkMadeWhileTheFaceJobHoldsTheIndexIsSavedByThatJob() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        library.share(.all)
        let reads = SlowBackend.Batches(held: true)
        var config = config(library)
        let reader = HeldFaceReader(reads: reads)
        config.faces = FaceSetup(source: "held", makeReader: { reader }) { _ in
            PoolFaceGrouper(options: FaceGrouping.Options(link: 0.85, minimumNeighbours: 3, accept: 0.6, merge: 0.85))
        }
        let photos = PhotoIndex(config: config)
        try photos.watch("reds", for: "red")
        // A wake reads no faces, so the face job below is the one that holds the index.
        try await photos.index(options: config.indexOptions, origin: .backgroundWake)
        let unread = try await photos.unreadMatches(for: "reds")
        #expect(unread.map(\.photo.id) == ["new-red"])

        let job = Task { try await photos.readFaces() }
        await reads.firstStarted()
        try await photos.markRead(unread)
        reads.release()
        _ = try await job.value
        let stored = try config.openIndex("", InMemoryPeopleStore(), .reading)
        #expect(try stored.watchMatches("reds", unreadOnly: true).isEmpty)
    }

    @Test func aPresetOnAModelWithoutAMeasuredBarIsRefusedAndAnAppsOwnScoreIsTaken() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = config(try library())
        config.model = try #require(SearchModel.catalog.first { $0.id == "metaclip2-b16" })
        let photos = PhotoIndex(config: config)
        let error = #expect(throws: PhotoIndexError.self) { try photos.watch("reds", for: "red") }
        guard case .unmeasuredBar(let model) = error else { Issue.record("refused with \(String(describing: error))"); return }
        #expect(model == "metaclip2-b16" && error?.code == "watch.unmeasured_bar")
        #expect(error?.suggestion.contains(".minimumScore(_:)") == true)
        #expect(error?.errorDescription?.contains(".minimumScore(_:)") == true)
        #expect(photos.watches.registered.isEmpty)
        try photos.watch("reds", for: "red", sensitivity: .minimumScore(0.5))
        #expect(photos.watches.registered.map(\.id) == ["reds"])
    }
}
