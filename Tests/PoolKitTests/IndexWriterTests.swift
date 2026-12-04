import CoreGraphics
import Darwin
import Foundation
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
@_spi(PoolCLI) import PoolPlacesTesting
import PoolSourcesTesting
import SQLite3
import Synchronization
import Testing

/// An encoder that takes `delay` per batch and finishes it even when the pass is cancelled, as a
/// Core ML prediction does, and says when each batch starts.
struct SlowBackend: EmbeddingBackend {
    let delay: Duration
    let batches: Batches

    final class Batches: Sendable {
        private struct State {
            var started = 0
            var made = 0
            var held: Bool
            var starting: [CheckedContinuation<Void, Never>] = []
            var loading: [CheckedContinuation<Void, Never>] = []
            var waiting: [CheckedContinuation<Void, Never>] = []
        }

        private let state: Mutex<State>

        /// `held`: a batch that starts waits until `release()` or until its pass is cancelled.
        init(held: Bool = false) {
            state = Mutex(State(held: held))
        }

        var count: Int { state.withLock { $0.started } }
        /// Encoders made: a model load each.
        var loads: Int { state.withLock { $0.made } }
        func load() {
            let loading = state.withLock { state in
                state.made += 1
                defer { state.loading = [] }
                return state.loading
            }
            for waiter in loading { waiter.resume() }
        }

        /// Returns once an encoder has been made.
        func loaded() async {
            await withCheckedContinuation { continuation in
                let made = state.withLock { state in
                    if state.made == 0 { state.loading.append(continuation) }
                    return state.made > 0
                }
                if made { continuation.resume() }
            }
        }

        func start() async {
            let starting = state.withLock { state in
                state.started += 1
                defer { state.starting = [] }
                return state.starting
            }
            for waiter in starting { waiter.resume() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let held = state.withLock { state in
                        if state.held { state.waiting.append(continuation) }
                        return state.held
                    }
                    if !held { continuation.resume() }
                }
            } onCancel: {
                release()
            }
        }

        /// Returns once a batch has started.
        func firstStarted() async {
            await withCheckedContinuation { continuation in
                let started = state.withLock { state in
                    if state.started == 0 { state.starting.append(continuation) }
                    return state.started > 0
                }
                if started { continuation.resume() }
            }
        }

        func release() {
            let waiting = state.withLock { state in
                state.held = false
                defer { state.waiting = [] }
                return state.waiting
            }
            for waiter in waiting { waiter.resume() }
        }
    }

    var imageSide: CGFloat { 16 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        batches.load()
        return Encoder(delay: delay, batches: batches)
    }

    func embed(text: String) async throws(ModelError) -> [Float] { [1, 0, 0] }

    struct Encoder: ImageEncoding {
        let delay: Duration
        let batches: Batches

        var batchSize: Int { 8 }

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            await batches.start()
            let delay = delay
            await Task.detached { try? await Task.sleep(for: delay) }.value
            return images.map { _ in [1, 0, 0] }
        }
    }
}

/// Photos in memory whose listing takes `delay`, and tells `listing` when one starts.
struct SlowListing: AssetSource {
    let base: InMemoryAssetSource
    let delay: Duration
    var listing: AsyncStream<Void>.Continuation?

    var id: String { base.id }
    func requireAccess() throws(SourceError) { try base.requireAccess() }

    func assets() async throws(SourceError) -> [PhotoRecord] {
        listing?.yield()
        let delay = delay
        await Task.detached { try? await Task.sleep(for: delay) }.value
        return try await base.assets()
    }

    func albums() async throws(SourceError) -> [PhotoAlbum] { try await base.albums() }
    func people() async throws(SourceError) -> [PhotoAlbum]? { try await base.people() }
    func namedFaces() async throws(SourceError) -> [NamedFace]? { try await base.namedFaces() }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }
}

/// A backend whose batches wait for their pass to be cancelled, and whose cancellation handler reads the
/// writer's status, as a host's may.
struct StatusReadingBackend: EmbeddingBackend {
    let directory: URL
    let started: AsyncStream<Void>.Continuation

    var imageSide: CGFloat { 16 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        Encoder(directory: directory, started: started)
    }

    func embed(text: String) async throws(ModelError) -> [Float] { [1, 0, 0] }

    struct Encoder: ImageEncoding {
        let directory: URL
        let started: AsyncStream<Void>.Continuation

        var batchSize: Int { 8 }

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            let (cancelled, cancel) = AsyncStream.makeStream(of: Void.self)
            await withTaskCancellationHandler {
                started.yield()
                for await _ in cancelled { }
            } onCancel: { [directory] in
                _ = IndexWriter.shared(for: directory).status
                cancel.finish()
            }
            return images.map { _ in nil }
        }
    }
}

/// A model whose load, like a cold Core ML compile, ignores cancellation and ends only once `load` is released.
struct ColdBackend: EmbeddingBackend {
    let load: HeldListing.Gate

    var imageSide: CGFloat { 16 }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        await load.wait()
        return SlowBackend.Encoder(delay: .zero, batches: .init())
    }

    func embed(text: String) async throws(ModelError) -> [Float] { [1, 0, 0] }
}

private struct InstalledPlaceNames: PlaceLookupLoading {
    var isInstalled: Bool { true }

    func lookup() throws(PlacesError) -> any PlaceLookup { FixedPlaceLookup([]) }
}

/// `count` photos in memory, encoded by `backend`, indexed into `directory`.
@available(macOS 26, iOS 26, visionOS 26, *)
func writerConfig(
    directory: URL, count: Int, backend: SlowBackend, listingDelay: Duration = .zero, listing: AsyncStream<Void>.Continuation? = nil,
) throws -> PoolConfig {
    let context = try #require(CGContext(
        data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
    ))
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
    let image = try #require(context.makeImage())
    let records = (0..<count).map { n in
        PhotoRecord(
            id: "photo-\(n)", source: "memory", contentSignature: "1", creationDate: Date(timeIntervalSince1970: Double(n)),
            modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false,
            pixelWidth: 16, pixelHeight: 12, duration: .zero,
        )
    }
    var config = PoolConfig.testing(directory: directory)
    let photos = InMemoryAssetSource(records: records, images: Dictionary(uniqueKeysWithValues: records.map { ($0.id, image) }))
    config.photoLibrary = SlowListing(base: photos, delay: listingDelay, listing: listing)
    config.people = InMemoryPeopleStore()
    config.makeEmbedding = { _ in backend }
    config.downloader = CannedDownloader()
    config.places = InstalledPlaceNames()
    config.textReader = FixedTextReader(text: nil)
    config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
    config.makePhotoLabeler = { FixedCategoryLabeler() }
    var options = IndexOptions()
    options.encoders = 1
    config.indexOptions = options
    // A test that resumes work by itself says so.
    config.resumesUnfinishedWork = false
    return config
}

/// Waits until `done`, failing the test after 5 s instead of hanging when the moment never comes.
/// Returns once the main thread has run everything handed to it before this call.
func mainThreadCaughtUp() async {
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
}

@available(macOS 26, iOS 26, visionOS 26, *)
func committed(_ config: PoolConfig) throws -> IndexProgress {
    try config.openIndex(config.model.signature, config.people, .reading).progress()
}

/// The time limit turns a pass that ends before the moment a test waits for into a failure, not a hang.
@Suite(.timeLimit(.minutes(1))) struct IndexWriterTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-writer-\(UUID().uuidString)")

    /// Another connection's write transaction on the index, as a writer that ignores the lock would hold.
    final class Contender: @unchecked Sendable {
        private let lock = NSLock()
        private var handle: OpaquePointer?

        /// Whether the write transaction is still held.
        var isHeld: Bool { lock.withLock { handle != nil } }

        init(_ database: URL) throws {
            try #require(sqlite3_open(database.path, &handle) == SQLITE_OK)
            try #require(sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        }

        func release() {
            lock.withLock {
                guard let handle else { return }
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                sqlite3_close(handle)
                self.handle = nil
            }
        }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aStopEndsAWaitForTheDatabaseAtOnceAndLetsItGo() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let listing = AsyncStream.makeStream(of: Void.self)
        let config = try writerConfig(
            directory: directory, count: 40, backend: SlowBackend(delay: .milliseconds(10), batches: .init()), listingDelay: .milliseconds(400),
            listing: listing.continuation)
        let index = PhotoIndex(config: config)
        let pass = Task { try await index.index() }
        // The pass has opened the index and lists the library for 400 ms; its first write then waits for this one.
        for await _ in listing.stream { break }
        let contender = try Contender(directory.appending(path: PhotoStore.fileName))
        defer { contender.release() }
        try await Task.sleep(for: .milliseconds(700))
        pass.cancel()
        // By order, not by the clock: the pass must come back while the other writer still holds its write. SQLite
        // alone would wait 30 s (`PhotoStore.busyTries`); after 20 s the watchdog lets the writer go, so a stop that
        // waited fails here instead of hanging, and a loaded Mac's few seconds never do.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(20))
            contender.release()
        }
        let result = await pass.result
        let returnedWhileHeld = contender.isHeld
        watchdog.cancel()
        #expect(returnedWhileHeld, "the stop waited for the other writer")
        #expect(throws: PhotoIndexError.self) { try result.get() }
        #expect(isStopped(result), "stopped with \(result)")
        // The lock is free the moment the pass returns.
        _ = try IndexLock(for: directory.appending(path: PhotoStore.fileName))
        contender.release()
        #expect(try await index.index().embedded == 40)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aBatchEncodedAfterAStopIsNotWrittenAndThePassReturnsWithinThatBatch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // The first batch is held open until the stop, so the stop always lands while it is in flight.
        let batches = SlowBackend.Batches(held: true)
        let config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .milliseconds(100), batches: batches))
        let index = PhotoIndex(config: config)
        let pass = Task { try await index.index() }
        await batches.firstStarted()
        pass.cancel()
        _ = await pass.result
        // The pass returns within that batch: no other starts.
        #expect(batches.count == 1)
        #expect(try committed(config).embedded == 0)
        _ = try IndexLock(for: directory.appending(path: PhotoStore.fileName))
    }

    @Test func anExpiryAfterTheStoreClosesAndBeforeTheLockGoesStillLetsGoOfTheLock() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appending(path: "index.sqlite")
        let lock = try IndexLock(for: database)
        defer { lock.release() }
        let held = HeldWrite()
        #expect(held.hold(lock))
        // A section closes its store first; closing may copy the log back, so the lock is still held meanwhile.
        held.letGo()
        #expect(held.expire())
        #expect(IndexLock.holder(for: database) == nil)
        held.end()
        #expect(!held.expire())
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aStopDuringAColdModelLoadReturnsAtOnceAndLeavesTheLoadBehind() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 8, backend: SlowBackend(delay: .zero, batches: .init()))
        let load = HeldListing.Gate()
        config.makeEmbedding = { _ in ColdBackend(load: load) }
        let pass = Task { try await PhotoIndex(config: config).index() }
        await load.started()
        pass.cancel()
        // The load is still held, so a pass that waited for it would never return and the suite's time limit fails.
        _ = await pass.result
        #expect(!load.isReleased)
        _ = try IndexLock(for: directory.appending(path: PhotoStore.fileName))
        load.release()
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func passesOfTwoConfigurationsOfOneDirectoryEachRunTheirOwn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let batches = SlowBackend.Batches()
        let config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .milliseconds(100), batches: batches))
        var folder = config
        let other = try #require(config.photoLibrary as? SlowListing).base
        folder.photoLibrary = InMemoryAssetSource(
            id: "folder", records: other.records.map { record in
                var moved = record
                moved.id = "folder-" + record.id
                moved.source = "folder"
                return moved
            }, images: Dictionary(uniqueKeysWithValues: other.records.map { ("folder-" + $0.id, other.images[$0.id]!) }))
        let first = Task { try await PhotoIndex(config: config).index() }
        await batches.firstStarted()
        async let again = PhotoIndex(config: config).index()
        async let folders = PhotoIndex(config: folder).index()
        _ = try await (first.value, again, folders)
        #expect(try committed(config).embedded == 32)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func passesAskedWhileOneRunsShareTheNextOne() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let batches = SlowBackend.Batches()
        let config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .milliseconds(200), batches: batches))
        let first = Task { try await PhotoIndex(config: config).index() }
        await batches.firstStarted()
        let index = PhotoIndex(config: config)
        let second = Task { try await index.index() }
        let third = Task { try await index.index() }
        // Another PhotoIndex of the same directory, spelled differently, waits for the same writer instead of failing.
        var other = config
        other.directory = directory.appending(path: "x/..")
        let fourth = Task { try await PhotoIndex(config: other).index() }
        let (a, b, c, d) = try await (first.value, second.value, third.value, fourth.value)
        #expect(a.embedded == 16)
        #expect(b.embedded == 0 && b.duration == c.duration && b.progress == c.progress)
        #expect(a.duration != b.duration && d.embedded == 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCallerThatLeavesAJoinedPassLeavesTheOthersRunning() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let batches = SlowBackend.Batches()
        let config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .milliseconds(200), batches: batches))
        let index = PhotoIndex(config: config)
        let first = Task { try await index.index() }
        await batches.firstStarted()
        let leaving = Task { try await index.index() }
        let staying = Task { try await index.index() }
        try await Task.sleep(for: .milliseconds(20))
        leaving.cancel()
        let left = await leaving.result
        #expect(isStopped(left), "left with \(left)")
        #expect(try await first.value.embedded == 16)
        #expect(try await staying.value.progress.embedded == 16)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func searchMakesNoIndexWhileAnotherProcessHoldsTheLockAndACustomIndexTakesTheLockToo() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = try writerConfig(directory: directory, count: 2, backend: SlowBackend(delay: .zero, batches: .init()))
        let held = try IndexLock(for: directory.appending(path: PhotoStore.fileName))
        do throws(PhotoIndexError) {
            _ = try await PhotoIndex(config: config).search(text: "red")
            Issue.record("searched an index no one may make now")
        } catch {
            #expect(error.code == "index.indexer_running")
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: PhotoStore.fileName).path))
        // A custom index elsewhere: the lock is taken before it is opened.
        config.openIndex = { _, _, _ throws(IndexError) in throw .storage("opened beside the held lock") }
        do throws(PhotoIndexError) {
            try await PhotoIndex(config: config).index()
            Issue.record("a custom index was written beside the held lock")
        } catch {
            #expect(error.code == "index.indexer_running")
        }
        withExtendedLifetime(held) { }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func searchReadsWhileAnotherWriterHoldsTheDatabase() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try writerConfig(directory: directory, count: 3, backend: SlowBackend(delay: .zero, batches: .init()))
        try await PhotoIndex(config: config).index()
        let held = try IndexLock(for: directory.appending(path: PhotoStore.fileName))
        let contender = try Contender(directory.appending(path: PhotoStore.fileName))
        defer { contender.release() }
        #expect(try await PhotoIndex(config: config).search(text: "red").totalCount == 3)
        withExtendedLifetime(held) { }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aStopCancelsTheRunningPassAndTheOneWaitingAndReturnsOnceTheDatabaseIsFree() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let batches = SlowBackend.Batches()
        let config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .milliseconds(100), batches: batches))
        let index = PhotoIndex(config: config)
        let running = Task { try await index.index() }
        await batches.firstStarted()
        let waiting = Task { try await index.index() }
        try await Task.sleep(for: .milliseconds(20))
        await IndexWriter.shared(for: directory).stop()
        _ = try IndexLock(for: directory.appending(path: PhotoStore.fileName))
        for task in [running, waiting] {
            let result = await task.result
            #expect(isStopped(result), "ran on: \(result)")
        }
    }

    /// A change the library announces at any moment of a pass, its last moments included (after the
    /// pass read the revision for the last time), is indexed by the pass its observer's call joins.
    @Test(arguments: [0, 30, 60, 90, 120, 150, 180, 210, 240])
    @available(macOS 26, iOS 26, visionOS 26, *) func aChangeAnnouncedAtAnyMomentOfAPassIsIndexedByThePassItsCallerJoins(afterMilliseconds delay: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 25, backend: SlowBackend(delay: .milliseconds(40), batches: .init()))
        let photos = try #require(config.photoLibrary as? SlowListing).base
        let library = SharingSource(id: photos.id, records: photos.records, images: photos.images)
        library.share(.only(Set(photos.records.prefix(24).map(\.id))))
        config.photoLibrary = library
        let index = PhotoIndex(config: config)
        let first = Task { try await index.index() }
        try await Task.sleep(for: .milliseconds(delay))
        library.reshare(.all)
        let joined = try await index.index()
        _ = try await first.value
        #expect(joined.progress.embedded == 25)
        #expect(try committed(config).embedded == 25)
    }

    #if os(macOS)
    // iOS gives a test no child process to exit.
    /// The child indexes until it kills itself, at a different moment of the pass each time.
    @Test(arguments: [15, 45, 80, 120, 170])
    @available(macOS 26, iOS 26, visionOS 26, *) func anIndexKilledMidPassOpensCleanAndTheNextPassFinishesItOnce(afterMilliseconds delay: Int) async throws {
        let directory = directory
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(processExitsWith: .signal(SIGKILL)) { [directory = directory as URL, delay = delay as Int] in
            let config = try writerConfig(directory: directory, count: 400, backend: SlowBackend(delay: .milliseconds(2), batches: .init()))
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(delay)) { kill(getpid(), SIGKILL) }
            _ = try? await PhotoIndex(config: config).index()
            try await Task.sleep(for: .seconds(10))
        }
        let database = directory.appending(path: PhotoStore.fileName)
        if FileManager.default.fileExists(atPath: database.path) {
            var handle: OpaquePointer?
            try #require(sqlite3_open(database.path, &handle) == SQLITE_OK)
            var statement: OpaquePointer?
            sqlite3_prepare_v2(handle, "PRAGMA integrity_check", -1, &statement, nil)
            #expect(sqlite3_step(statement) == SQLITE_ROW)
            #expect(String(cString: sqlite3_column_text(statement, 0)) == "ok")
            sqlite3_finalize(statement)
            sqlite3_close(handle)
        }
        let config = try writerConfig(directory: directory, count: 400, backend: SlowBackend(delay: .zero, batches: .init()))
        // Killed while the first pass was still migrating, the index has nothing committed yet.
        let before = (try? committed(config).embedded) ?? 0
        let summary = try await PhotoIndex(config: config).index()
        #expect(before + summary.embedded == 400)
        #expect(try committed(config).embedded == 400)
    }
    #endif
}

func isStopped<T>(_ result: Result<T, any Error>) -> Bool {
    guard case .failure(let error) = result, case .indexing(.cancelled)? = error as? PhotoIndexError else { return false }
    return true
}
