import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// A library that notes the order its photos' images are asked for in.
private final class OrderedLibrary: AssetSource {
    let id = "photos"
    let records: [PhotoRecord]
    let albumList: [PhotoAlbum]
    let image: CGImage
    let loaded = Mutex<[String]>([])

    init(records: [PhotoRecord], albums: [PhotoAlbum] = [], image: CGImage) {
        self.records = records
        albumList = albums
        self.image = image
    }

    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { records }
    func albums() async throws(SourceError) -> [PhotoAlbum] { albumList }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        loaded.withLock { $0.append(asset.id) }
        return image
    }
}

/// `index(startingWith:)` says where a pass starts, and never what it covers.
@Suite(.timeLimit(.minutes(1))) struct StartOrderTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-start-\(UUID().uuidString)")

    /// Photos `p6` down to `p1`, taken on day 6 down to day 1, `p2` and `p1` in the album "Trip".
    private func library() throws -> OrderedLibrary {
        let records = (1...6).reversed().map { day in
            PhotoRecord(
                id: "p\(day)", source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(day) * 86_400),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12,
                duration: .zero)
        }
        return OrderedLibrary(
            records: records, albums: [PhotoAlbum(id: "trip", title: "Trip", kind: .album, photoIDs: ["p2", "p1"])],
            image: try #require(Colours.image((1, 0, 0))))
    }

    private func photos(_ library: any AssetSource, embedding: @escaping @Sendable () throws(ModelError) -> any EmbeddingBackend<ModelError> = { ColorBackend() }) -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ throws(ModelError) in try embedding() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.indexOptions.localWorkers = 1
        config.resumesUnfinishedWork = false
        return PhotoIndex(config: config)
    }

    @Test func aPassStartsWithThePhotosNamedAndIndexesEveryOther() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = photos(library)
        var days = PhotoQuery()
        (days.from, days.to) = (Date(timeIntervalSince1970: 2 * 86_400), Date(timeIntervalSince1970: 4 * 86_400))
        let summary = try await photos.index(startingWith: days)
        #expect(summary.embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p3", "p2", "p6", "p5", "p4", "p1"])
        // The pass ended well: nothing is left unfinished, so no order is left for the next pass.
        #expect(photos.unfinished.isEmpty)
    }

    /// Days 2 and 3 of the library.
    private var twoDays: PhotoQuery {
        var days = PhotoQuery()
        (days.from, days.to) = (Date(timeIntervalSince1970: 2 * 86_400), Date(timeIntervalSince1970: 4 * 86_400))
        return days
    }

    @Test func aPassThatGoesOnAfterAKillStartsWhereTheCutOneWasAsked() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // What a process killed during `index(startingWith:)` leaves beside the index; this process has named no order.
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .index, startingWith: twoDays, started: Date()))
        let library = try library()
        let photos = photos(library)
        #expect(photos.unfinished.map(\.startingWith) == [twoDays])
        #expect(try await photos.index().embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p3", "p2", "p6", "p5", "p4", "p1"])
        #expect(photos.unfinished.isEmpty)
    }

    @Test func aCallThatFailsLeavesItsOrderInUnfinishedAndThePlainCallAfterItGoesOnWithIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let broken = photos(library) { () throws(ModelError) in throw .loadFailed("no model") }
        await #expect(throws: PhotoIndexError.self) { try await broken.index(startingWith: twoDays) }
        #expect(library.loaded.withLock { $0.isEmpty })
        #expect(broken.unfinished.map(\.startingWith) == [twoDays])

        #expect(try await photos(library).index().embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p3", "p2", "p6", "p5", "p4", "p1"])
    }

    @Test func aLaterCallReplacesTheOrderLeftAndNamingEveryPhotoGoesBackToTheNewest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .index, startingWith: twoDays, started: Date()))
        let library = try library()
        let photos = photos(library)
        #expect(try await photos.index(startingWith: PhotoQuery()).embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p6", "p5", "p4", "p3", "p2", "p1"])
        #expect(photos.unfinished.isEmpty)
    }

    /// Also a pass that skips iCloud, as PoolKit's own do: it writes no entry, and goes on with the cut pass's, which it ends.
    @Test(arguments: [false, true]) func aPassTurnedWhileItRunsWritesTheNewOrderIntoTheEntryItEnds(skipsICloud: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        if skipsICloud { WorkIntents(directory: directory).begin(UnfinishedWork(kind: .index, started: Date())) }
        let records = (1...6).reversed().map { day in
            PhotoRecord(
                id: "p\(day)", source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(day) * 86_400),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12,
                duration: .zero)
        }
        let image = try #require(Colours.image((1, 0, 0)))
        var library = RunsSource(id: "photos", records: records, images: Dictionary(uniqueKeysWithValues: records.map { ($0.id, image) }))
        let index = Mutex<PhotoIndex?>(nil)
        let noted = Mutex(false)
        let turn = Mutex<Task<Void, Never>?>(nil)
        let asked = twoDays
        library.between = { handed in
            guard let photos = index.withLock({ $0 }) else { return nil }
            if handed == 2 {
                // A second call names other photos while the first pass waits for its listing.
                turn.withLock { $0 = Task { _ = try? await photos.index(startingWith: asked) } }
                _ = await Self.eventually { photos.writer.startingWith == asked }
            } else {
                // The pass asked again at its next page, and its entry now holds the order a kill would go on with.
                let written = await Self.eventually { photos.unfinished.contains { $0.kind == .index && $0.startingWith == asked } }
                noted.withLock { $0 = written }
            }
            return nil
        }
        let photos = photos(library)
        index.withLock { $0 = photos }
        if skipsICloud {
            var local = photos.config.indexOptions
            local.remoteWorkers = 0
            #expect(try await photos.index(options: local, origin: .poolKit).embedded == 6)
        } else {
            #expect(try await photos.index().embedded == 6)
        }
        await turn.withLock { $0 }?.value
        #expect(noted.withLock { $0 })
        #expect(photos.unfinished.isEmpty)
    }

    /// Polls `condition` until it holds, for two seconds at most, and says whether it did.
    private static func eventually(_ condition: @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline, (try? await Task.sleep(for: .milliseconds(2))) != nil else { return false }
        }
        return true
    }

    @Test func anAlbumCountsOnceItIsSaved() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        var trip = PhotoQuery()
        trip.albums = ["Trip"]
        // This library's listing is saved whole, albums included, before anything is embedded: the album counts from the first page.
        let summary = try await photos(library).index(startingWith: trip)
        #expect(summary.embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p2", "p1", "p6", "p5", "p4", "p3"])

    }

    @Test func aNameTheIndexDoesNotHoldStartsWithTheNewest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        var unknown = PhotoQuery()
        unknown.albums = ["No such album"]
        #expect(try await photos(library).index(startingWith: unknown).embedded == 6)
        #expect(library.loaded.withLock { $0 } == ["p6", "p5", "p4", "p3", "p2", "p1"])
    }

    @Test func aStartOrderThatCannotBeAnsweredIsRefusedBeforeAnyPass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = photos(library)
        var person = PhotoQuery()
        person.people = ["Nino"]
        let unsupported = await #expect(throws: PhotoIndexError.self) { try await photos.index(startingWith: person) }
        #expect(unsupported?.code == PhotoIndexError.notSupported("").code)
        var crossed = PhotoQuery()
        crossed.kinds = [.screenshot]
        crossed.excludeScreenshots = true
        let conflict = await #expect(throws: PhotoIndexError.self) { try await photos.index(startingWith: crossed) }
        #expect(conflict?.code == PhotoIndexError.search(.invalidQuery(.conflict(.screenshotsExcluded))).code)
        #expect(library.loaded.withLock { $0.isEmpty })
        #expect(photos.writer.startingWith == nil)
    }
}
