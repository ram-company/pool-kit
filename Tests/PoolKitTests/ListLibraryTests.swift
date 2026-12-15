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

/// A model whose files arrive later: until then it cannot load, and it counts every time it is asked.
private struct LateModel: EmbeddingBackend {
    final class Arrival: Sendable {
        let state = Mutex<(arrived: Bool, asked: Int)>((false, 0))
        var asked: Int { state.withLock { $0.asked } }
        func arrive() { state.withLock { $0.arrived = true } }

        func ask() throws(ModelError) {
            guard state.withLock({ state in
                state.asked += 1
                return state.arrived
            }) else { throw .loadFailed("no model yet") }
        }
    }

    let arrival: Arrival
    var imageSide: CGFloat { 64 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        try arrival.ask()
        return ColorBackend.Encoder()
    }

    func embed(text: String) async throws(ModelError) -> [Float] {
        try arrival.ask()
        return try await ColorBackend().embed(text: text)
    }
}

/// `listLibrary()` lists the library into the index with no model, so its dates and places are there while the model downloads.
@Suite(.timeLimit(.minutes(1))) struct ListLibraryTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-list-\(UUID().uuidString)")
    static let home = Coordinate(latitude: 41.69, longitude: 44.80)

    /// Photos `p6` down to `p1`, taken on day 6 down to day 1, listed two at a time; the even days are at home.
    private func library() throws -> RunsSource {
        let records = (1...6).reversed().map { day in
            PhotoRecord(
                id: "p\(day)", source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(day) * 86_400),
                modificationDate: nil, location: day.isMultiple(of: 2) ? Self.home : nil, kind: .photo, isScreenshot: false, isFavorite: false,
                pixelWidth: 16, pixelHeight: 12, duration: .zero)
        }
        let image = try #require(Colours.image((1, 0, 0)))
        var library = RunsSource(id: "photos", records: records, images: Dictionary(uniqueKeysWithValues: records.map { ($0.id, image) }))
        library.keepsHistory = true
        return library
    }

    private func photos(
        _ library: RunsSource, model: @escaping @Sendable () throws(ModelError) -> any EmbeddingBackend<ModelError> = { ColorBackend() },
    ) -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ throws(ModelError) in try model() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.indexOptions.localWorkers = 1
        config.resumesUnfinishedWork = false
        return PhotoIndex(config: config)
    }

    /// The photos with a location, newest first: a search by filters alone, which no vector answers.
    private static var located: PhotoQuery {
        var query = PhotoQuery()
        query.hasLocation = true
        query.sort = .newest
        return query
    }

    @Test func aFreshInstallListsWithoutTheModelThenIndexesWithoutListingAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library = try library()
        let arrival = LateModel.Arrival()
        let box = Mutex<PhotoIndex?>(nil)
        let seen = Mutex<[Int: [String]]>([:])
        // Asked between two runs of the listing: the runs before are in the index already.
        library.between = { handed in
            guard let photos = box.withLock({ $0 }) else { return nil }
            let found = try? await photos.search(Self.located).matches.map(\.photo.id)
            seen.withLock { $0[handed] = found }
            return nil
        }
        let photos = photos(library) { LateModel(arrival: arrival) }
        box.withLock { $0 = photos }

        let listed = try await photos.listLibrary()
        #expect(listed.embedded == 0 && listed.progress.total == 6 && listed.progress.embedded == 0)
        #expect(seen.withLock { $0 } == [2: ["p6"], 4: ["p6", "p4"]])
        #expect(photos.unfinished.isEmpty)
        #expect(photos.status == .idle)
        #expect(try await photos.search(Self.located).matches.map(\.photo.id) == ["p6", "p4", "p2"])
        #expect(try await photos.locations().map(\.id) == ["p6", "p4", "p2"])
        // Neither the listing nor a search by filters asked the model for anything.
        #expect(arrival.asked == 0)
        #expect(library.log.listings.withLock { $0 } == 1)

        arrival.arrive()
        let indexed = try await photos.index()
        #expect(indexed.embedded == 6 && indexed.progress.isComplete)
        // The pass asked the library what changed, and did not list it again.
        #expect(library.log.listings.withLock { $0 } == 1)
        #expect(try await photos.search(text: "red").matches.count == 6)
        // Listed again with every vector there, it reads only what changed, and says the index is ready.
        #expect(try await photos.listLibrary().progress.isComplete)
        #expect(library.log.listings.withLock { $0 } == 1)
        if case .ready = photos.status { } else { Issue.record("status is \(photos.status)") }
    }

    @Test func aModelThatCannotBeMadeDoesNotStopTheListing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = photos(try library()) { () throws(ModelError) in throw .loadFailed("no such model") }
        #expect(try await photos.listLibrary().progress.total == 6)
        #expect(try await photos.progress().total == 6)
    }

    @Test func aListingCutShortKeepsItsRunsAndIsNotTriedAgainByItself() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library = try library()
        let fails = Mutex(true)
        library.between = { handed in handed == 4 && fails.withLock { $0 } ? .unreadable("the library stopped answering") : nil }
        let photos = photos(library)
        await #expect(throws: PhotoIndexError.self) { try await photos.listLibrary() }
        // Four photos are saved, the library counts six, and nothing waits to be gone on with.
        #expect(try await photos.search(Self.located).matches.map(\.photo.id) == ["p6", "p4"])
        #expect(try await !photos.progress().isComplete)
        #expect(photos.unfinished.isEmpty)

        fails.withLock { $0 = false }
        let indexed = try await photos.index()
        #expect(indexed.embedded == 6 && indexed.progress.total == 6 && indexed.progress.isComplete)
    }

    @Test func aPassAndAListingThatWaitTogetherEachGetTheirOwnSummary() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library = try library()
        let (held, hold) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        // The first listing waits after its first run until a pass and another listing have been asked for.
        library.between = { handed in
            if handed == 2 {
                hold.yield()
                for await _ in released { break }
            }
            return nil
        }
        let photos = photos(library)
        async let first = photos.listLibrary()
        for await _ in held { break }
        async let pass = photos.index()
        async let second = photos.listLibrary()
        // Long enough for both to wait behind the first listing, where a run is shared by those asking for the same.
        try await Task.sleep(for: .milliseconds(100))
        release.yield()
        #expect(try await first.embedded == 0)
        // Whichever was asked first, the pass embeds and the listing does not: neither took the other's run.
        #expect(try await pass.embedded == 6)
        #expect(try await second.embedded == 0)
    }
}
