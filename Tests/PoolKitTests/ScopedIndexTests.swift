import CoreGraphics
import Foundation
import GRDB
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolFaceGrouping
import PoolFacesTesting
@_spi(PoolCLI) @testable import PoolIndexSQLite
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// A library that records which photos were loaded for embedding.
private final class ScopedLibrary: AssetSource {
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

/// `index(in:)` lists the library, embeds only photos matching the query, and stops there.
@Suite(.timeLimit(.minutes(1))) struct ScopedIndexTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-scoped-\(UUID().uuidString)")

    private func library() throws -> ScopedLibrary {
        let records = (1...6).reversed().map { day in
            PhotoRecord(
                id: "p\(day)", source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(day) * 86_400),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: day == 5, pixelWidth: 16, pixelHeight: 12,
                duration: .zero)
        }
        return ScopedLibrary(
            records: records, albums: [PhotoAlbum(id: "trip", title: "Trip", kind: .album, photoIDs: ["p2", "p1"])],
            image: try #require(Colours.image((1, 0, 0))))
    }

    private func config(_ library: any AssetSource) -> PoolConfig {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ throws(ModelError) in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.indexOptions.localWorkers = 1
        config.resumesUnfinishedWork = false
        return config
    }

    @Test func indexInDateRangeEmbedsOnlyMatchingPhotosAndStops() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        var days = PhotoQuery()
        (days.from, days.to) = (Date(timeIntervalSince1970: 2 * 86_400), Date(timeIntervalSince1970: 4 * 86_400))

        let summary = try await photos.index(in: days)
        #expect(summary.embedded == 2)
        #expect(library.loaded.withLock { $0 } == ["p3", "p2"])
        #expect(summary.progress.total == 6)
        #expect(summary.progress.embedded == 2)
        #expect(!summary.progress.isComplete)
        #expect(photos.unfinished.isEmpty)

        // Running again with the same scope embeds nothing more.
        let second = try await photos.index(in: days)
        #expect(second.embedded == 0)
        #expect(library.loaded.withLock { $0 } == ["p3", "p2"])
    }

    @Test func indexInAlbumListsFirstThenEmbedsOnlyThatAlbum() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        var trip = PhotoQuery()
        trip.albums = ["Trip"]

        let summary = try await photos.index(in: trip)
        #expect(summary.embedded == 2)
        #expect(library.loaded.withLock { $0 } == ["p2", "p1"])
        #expect(!summary.progress.isComplete)
        #expect(photos.unfinished.isEmpty)
    }

    @Test func indexInUnknownAlbumThrowsAndLeavesNothingUnfinished() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        let photos = PhotoIndex(config: config(library))
        var missing = PhotoQuery()
        missing.albums = ["NoSuchAlbum"]

        await #expect { try await photos.index(in: missing) } throws: { ($0 as? PhotoIndexError)?.code == "index.unknown_name" }
        #expect(library.loaded.withLock { $0.isEmpty })
        #expect(photos.unfinished.isEmpty)
    }

    @Test func indexInRefusesPersonFilterAndInvalidDateRange() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = PhotoIndex(config: config(try library()))
        var byPerson = PhotoQuery()
        byPerson.people = ["Maya"]
        await #expect { try await photos.index(in: byPerson) } throws: { ($0 as? PhotoIndexError)?.code == "not_supported" }

        var badDates = PhotoQuery()
        (badDates.from, badDates.to) = (Date(timeIntervalSince1970: 5 * 86_400), Date(timeIntervalSince1970: 2 * 86_400))
        await #expect { try await photos.index(in: badDates) } throws: { ($0 as? PhotoIndexError)?.code == "search.invalid_query" }
    }

    @Test func indexInWithFacesReadsFacesOnlyForMatchingPhotos() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try library()
        var cfg = config(library)
        let faceReads = Mutex(0)
        var faces = MadeUpFaces()
        let vector = faces.face(of: 1)
        let reader = FixedFaceReader { _ in
            faceReads.withLock { $0 += 1 }
            return [FoundFace(
                box: FaceBox(x: 0.25, y: 0.25, width: 0.5, height: 0.5), pixels: 200, quality: 0.9, roll: 0, yaw: 0, pitch: 0, sharpness: nil,
                eyeOpenness: nil, vector: FaceVector(source: "made-up", revision: "1", confidence: nil, values: vector))]
        }
        cfg.faces = FaceSetup(source: "made-up", makeReader: { reader }) { _ in
            PoolFaceGrouper(options: FaceGrouping.Options(link: 0.85, minimumNeighbours: 1, accept: 0.6, merge: 0.85))
        }
        let photos = PhotoIndex(config: cfg)
        var trip = PhotoQuery()
        trip.albums = ["Trip"]

        let summary = try await photos.index(in: trip)
        #expect(summary.embedded == 2)
        #expect(faceReads.withLock { $0 } == 2)
        #expect(try await photos.people().first?.photoCount == 2)
        #expect(photos.unfinished.isEmpty)
    }

    /// As when the system ends an app's time: the store is told to stop while a statement runs.
    @Test func aScopedPassCutWhileItReadsTheIndexStaysToBeResumed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var cfg = config(try library())
        let open = cfg.openIndex
        cfg.openIndex = { (signature, people, access) throws(IndexError) in
            let index = try open(signature, people, access)
            if access == .writing, let store = index as? PhotoStore {
                try store.read { db in
                    db.trace { [weak store] event in if event.description.contains("embedding.photoID IS NULL") { store?.stopWriting() } }
                }
            }
            return index
        }
        let photos = PhotoIndex(config: cfg)
        var trip = PhotoQuery()
        trip.albums = ["Trip"]

        let error = await #expect(throws: PhotoIndexError.self) { try await photos.index(in: trip) }
        #expect(error?.code == "indexing.cancelled")
        #expect(photos.unfinished.map(\.scope?.albums) == [["Trip"]])
    }

    @Test func unfinishedScopedPassResumesOnlyItsScope() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var trip = PhotoQuery()
        trip.albums = ["Trip"]
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .index, scope: trip, started: Date()))

        let library = try library()
        var cfg = config(library)
        cfg.resumesUnfinishedWork = true
        let photos = PhotoIndex(config: cfg)

        let deadline = ContinuousClock.now + .seconds(10)
        while !photos.unfinished.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(photos.unfinished.isEmpty)
        #expect(library.loaded.withLock { $0 } == ["p2", "p1"])
        #expect(try await photos.progress().embedded == 2)
    }
}
