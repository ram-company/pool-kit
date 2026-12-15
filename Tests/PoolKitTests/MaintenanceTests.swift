import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolSchedulingTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// A library split between the device and iCloud: photos in `onDevice` load locally, the rest only remotely.
final class DeviceAndCloudSource: AssetSource {
    private struct Library {
        var base: InMemoryAssetSource
        var onDevice: Set<String>
    }

    private let library: Mutex<Library>

    init(base: InMemoryAssetSource, onDevice: Set<String> = []) {
        library = Mutex(Library(base: base, onDevice: onDevice))
    }

    private var base: InMemoryAssetSource { library.withLock { $0.base } }

    /// A new photo taken on the device, with the image of the first one.
    func take(_ id: String) {
        library.withLock { library in
            guard var record = library.base.records.first else { return }
            library.base.images[id] = library.base.images[record.id]
            record.id = id
            library.base.records.append(record)
            library.onDevice.insert(id)
        }
    }

    /// Photos already in the library come down to the device.
    func download(_ ids: some Sequence<String>) {
        library.withLock { $0.onDevice.formUnion(ids) }
    }

    var id: String { base.id }
    var hasRemoteStore: Bool { true }
    var hasRemoteLane: Bool { true }
    func requireAccess() throws(SourceError) { try base.requireAccess() }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func albums() async throws(SourceError) -> [PhotoAlbum] { try await base.albums() }
    func people() async throws(SourceError) -> [PhotoAlbum]? { try await base.people() }
    func namedFaces() async throws(SourceError) -> [NamedFace]? { try await base.namedFaces() }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }

    func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage? {
        guard lane == .remote || library.withLock({ $0.onDevice.contains(asset.id) }) else { return nil }
        return try? await base.image(for: asset, longSide: side)
    }
}

/// Reads of the index's counts that wait at the gate once `held` is set, and the passes that ran.
final class HeldReads: Sendable {
    let gate = HeldListing.Gate()
    let held = Mutex(false)
    let runs = Mutex(0)
}

/// A library in iCloud whose every load from the device runs out of time.
struct TimingOutSource: AssetSource {
    let base: InMemoryAssetSource

    var id: String { base.id }
    var hasRemoteStore: Bool { true }
    var hasRemoteLane: Bool { true }
    func requireAccess() throws(SourceError) { try base.requireAccess() }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func albums() async throws(SourceError) -> [PhotoAlbum] { try await base.albums() }
    func people() async throws(SourceError) -> [PhotoAlbum]? { try await base.people() }
    func namedFaces() async throws(SourceError) -> [NamedFace]? { try await base.namedFaces() }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }

    func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage? {
        throw LoadTimedOut()
    }
}

/// A library whose listing, like PhotoKit's, ignores cancellation and returns only once released.
struct HeldListing: AssetSource {
    final class Gate: Sendable {
        private let state = Mutex<(started: Bool, released: Bool, waiting: [CheckedContinuation<Void, Never>], starts: [CheckedContinuation<Void, Never>])>(
            (false, false, [], []))

        func wait() async {
            let starts = state.withLock { state in
                state.started = true
                defer { state.starts = [] }
                return state.starts
            }
            for start in starts { start.resume() }
            await withCheckedContinuation { continuation in
                let released = state.withLock { state in
                    if !state.released { state.waiting.append(continuation) }
                    return state.released
                }
                if released { continuation.resume() }
            }
        }

        /// Returns once a listing has started.
        func started() async {
            await withCheckedContinuation { continuation in
                let started = state.withLock { state in
                    if !state.started { state.starts.append(continuation) }
                    return state.started
                }
                if started { continuation.resume() }
            }
        }

        private let reads = Mutex<(listed: Bool, albums: Int, listeners: [CheckedContinuation<Void, Never>])>((false, 0, []))

        func noteListed() {
            let listeners = reads.withLock { reads in
                reads.listed = true
                defer { reads.listeners = [] }
                return reads.listeners
            }
            for listener in listeners { listener.resume() }
        }

        func noteAlbums() { reads.withLock { $0.albums += 1 } }
        var albumReads: Int { reads.withLock { $0.albums } }

        /// Returns once a held listing has returned its photos.
        func listed() async {
            await withCheckedContinuation { continuation in
                let listed = reads.withLock { reads in
                    if !reads.listed { reads.listeners.append(continuation) }
                    return reads.listed
                }
                if listed { continuation.resume() }
            }
        }

        func release() {
            let waiting = state.withLock { state in
                state.released = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for waiter in waiting { waiter.resume() }
        }

        var isReleased: Bool { state.withLock { $0.released } }
    }

    let base: InMemoryAssetSource
    let gate: Gate
    /// Holds the check of what the person shares instead of the listing.
    var holdsSharing = false

    var id: String { base.id }
    func requireAccess() throws(SourceError) { try base.requireAccess() }
    func readable() async -> ReadablePhotos {
        if holdsSharing { await gate.wait() }
        return .all
    }
    func assets() async throws(SourceError) -> [PhotoRecord] {
        if !holdsSharing { await gate.wait() }
        defer { gate.noteListed() }
        return try await base.assets()
    }
    func albums() async throws(SourceError) -> [PhotoAlbum] {
        gate.noteAlbums()
        return try await base.albums()
    }
    func people() async throws(SourceError) -> [PhotoAlbum]? { try await base.people() }
    func namedFaces() async throws(SourceError) -> [NamedFace]? { try await base.namedFaces() }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }
}

/// A model that loads and then fails every batch: a pass lists the library and embeds nothing.
struct FailingBackend: EmbeddingBackend {
    var imageSide: CGFloat { 16 }
    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { Encoder() }
    func embed(text: String) async throws(ModelError) -> [Float] { [1, 0, 0] }

    struct Encoder: ImageEncoding {
        var batchSize: Int { 8 }
        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] { throw .loadFailed("no model") }
    }
}

@Suite(.timeLimit(.minutes(1))) struct MaintenanceTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-maintenance-\(UUID().uuidString)")
    /// One app per test: the maintenance task belongs to the app, as in a real process.
    let bundle = "com.example.photos\(UUID().uuidString.prefix(8))"
    var task: String { bundle + ".pool.maintenance" }

    @available(macOS 26, iOS 26, visionOS 26, *)
    private func config(
        count: Int = 16, delay: Duration = .zero, batches: SlowBackend.Batches = .init(), scheduler: ManualScheduler, in folder: String? = nil,
    ) throws -> PoolConfig {
        let directory = folder.map { directory.appending(path: $0) } ?? directory
        var config = try writerConfig(directory: directory, count: count, backend: SlowBackend(delay: delay, batches: batches))
        config.scheduler = scheduler
        return config
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func registrationNamesTheInfoPlistEntryThatIsMissing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let noMode = ManualScheduler(bundleIdentifier: bundle, info: [BackgroundTaskEntries.permittedIdentifiersKey: [task]])
        let withoutMode = PhotoIndex(config: try config(scheduler: noMode))
        do throws(PhotoIndexError) {
            try withoutMode.registerBackgroundTasks()
            Issue.record("registered without the processing mode")
        } catch {
            #expect(error.code == "scheduling.missing_info_plist_entry")
            #expect(error.suggestion.contains("UIBackgroundModes") && error.suggestion.contains("processing"))
        }
        let otherApp = bundle + ".other"
        let noID = ManualScheduler(bundleIdentifier: otherApp, info: [BackgroundTaskEntries.backgroundModesKey: ["processing"]])
        let withoutID = PhotoIndex(config: try config(scheduler: noID))
        do throws(PhotoIndexError) {
            try withoutID.registerBackgroundTasks()
            Issue.record("registered an id the Info.plist does not permit")
        } catch {
            guard case .scheduling(.missingInfoPlistEntry(let key, let value)) = error else { Issue.record("\(error)"); return }
            #expect(key == "BGTaskSchedulerPermittedIdentifiers" && value == otherApp + ".pool.maintenance")
        }
        #expect(noMode.registered.isEmpty && noID.registered.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aSecondRegistrationOfTheSameIndexRegistersNothingMore() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let config = try config(scheduler: scheduler)
        try PhotoIndex(config: config).registerBackgroundTasks()
        try PhotoIndex(config: config).registerBackgroundTasks()
        #expect(scheduler.registered == [task])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeWithNothingToDoNeverLoadsTheModelAndLeavesASuccessor() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        try await PhotoIndex(config: try config(scheduler: scheduler)).index()
        let batches = SlowBackend.Batches()
        let index = PhotoIndex(config: try config(batches: batches, scheduler: scheduler))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        #expect(await wake.completed())
        #expect(batches.loads == 0)
        #expect(scheduler.pending[task] != nil)
        #expect(index.lastBackgroundPass?.outcome == .finished)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anExpiredWakeStopsWithinTheBatchInFlightAndLeavesASuccessor() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(count: 40, batches: batches, scheduler: scheduler))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        await batches.firstStarted()
        // The batch is held until the expiry cancels the pass, so it is in flight when the wake expires.
        wake.expire()
        #expect(await wake.completed() == false)
        #expect(batches.count == 1)
        #expect(wake.completions == [false])
        #expect(scheduler.pending[task] != nil)
        #expect(index.lastBackgroundPass?.outcome == .interrupted)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeIsRecordedAsInterruptedBeforeItsWorkAndWritesNothingAfterItExpires() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(count: 40, batches: batches, scheduler: scheduler))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        await batches.firstStarted()
        // A kill now, with no expiry, still leaves the wake on record.
        #expect(index.lastBackgroundPass?.outcome == .interrupted)
        let file = directory.appending(path: Maintenance.fileName)
        let before = try Data(contentsOf: file)
        wake.expire()
        #expect(await wake.completed() == false)
        #expect(try Data(contentsOf: file) == before)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeThatExpiresWhileItReadsTheCountsWritesNothingAndStartsNoPass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let index = PhotoIndex(config: try config(scheduler: scheduler))
        let maintenance = try index.maintenance()
        let reads = HeldReads()
        try maintenance.register(
            options: IndexOptions(), hasRemoteStore: false,
            run: { _, _, _ in
                reads.runs.withLock { $0 += 1 }
                return .failure(.indexing(.cancelled))
            },
            progress: {
                if reads.held.withLock({ $0 }) { await reads.gate.wait() }
                return nil
            })
        try await maintenance.setKeepsCurrent(true)
        let file = directory.appending(path: Maintenance.fileName)
        let before = try Data(contentsOf: file)
        reads.held.withLock { $0 = true }
        let wake = try #require(scheduler.wake(task))
        await reads.gate.started()
        wake.expire()
        reads.gate.release()
        #expect(await wake.completed() == false)
        #expect(try Data(contentsOf: file) == before)
        #expect(reads.runs.withLock { $0 } == 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func everyOutcomeLeavesASuccessorAndOnlyWakesThatFindNothingBackOff() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var failing = try config(scheduler: scheduler)
        failing.makeEmbedding = { _ throws(ModelError) in throw .loadFailed("no model") }
        let index = PhotoIndex(config: failing)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        _ = Maintenance.shared(identifier: task, scheduler: scheduler, writer: index.writer, now: { now })
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        for _ in 0..<2 {
            let wake = try #require(scheduler.wake(task))
            #expect(await wake.completed() == false)
            #expect(scheduler.pending[task] != nil)
        }
        guard case .failed(let code) = index.lastBackgroundPass?.outcome else { Issue.record("not failed"); return }
        #expect(code == "model.load_failed")
        // Two wakes that yielded nothing: the next is asked for four times the first delay later.
        let next = try #require(scheduler.pending[task])
        #expect(next.earliestBegin == now.addingTimeInterval(4 * Maintenance.firstDelay))
        #expect(Maintenance.delay(afterIdleWakes: 40) == Maintenance.longestDelay)
    }

    /// Two wakes the system ends while their pass runs, each reporting `reported` before it stops.
    @available(macOS 26, iOS 26, visionOS 26, *)
    private func twoExpiredWakes(
        before: IndexProgress = IndexProgress(total: 40, embedded: 0, failed: 0, located: 0), reporting reported: [IndexStatus]
    ) async throws -> MaintenanceRequest {
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let index = PhotoIndex(config: try config(scheduler: scheduler))
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        _ = Maintenance.shared(identifier: task, scheduler: scheduler, writer: index.writer, now: { now })
        let maintenance = try index.maintenance()
        let passes = AsyncStream.makeStream(of: Void.self)
        try maintenance.register(
            options: IndexOptions(), hasRemoteStore: false,
            run: { _, _, progress in
                for status in reported { progress(status) }
                passes.continuation.yield()
                // Runs until the expiry stops it, before any summary.
                try? await Task.sleep(for: .seconds(60))
                return .failure(.indexing(.cancelled))
            },
            // By default forty photos left, none known to be only in iCloud: as after a listing that found new iCloud-only rows.
            progress: { before })
        try await maintenance.setKeepsCurrent(true)
        var started = passes.stream.makeAsyncIterator()
        for _ in 0..<2 {
            let wake = try #require(scheduler.wake(task))
            _ = await started.next()
            wake.expire()
            #expect(await wake.completed() == false)
        }
        return try #require(scheduler.pending[task])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func wakesTheSystemEndsAfterTheyFinishedPhotosAskForTheNextAsSoonAsTheFirst() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let next = try await twoExpiredWakes(reporting: [
            .embedding(IndexProgress(total: 40, embedded: 0, failed: 0, located: 0), photosPerSecond: 0),
            .embedding(IndexProgress(total: 40, embedded: 8, failed: 0, located: 0), photosPerSecond: 4),
        ])
        #expect(next.earliestBegin == Date(timeIntervalSinceReferenceDate: 800_000_000).addingTimeInterval(Maintenance.firstDelay))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func wakesTheSystemEndsBeforeTheyFinishAPhotoBackOffLikeIdleOnes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let next = try await twoExpiredWakes(reporting: [.readingLibrary(nil)])
        // The second wake asked for its successor as it began, after one idle wake: twice the first delay.
        #expect(next.earliestBegin == Date(timeIntervalSinceReferenceDate: 800_000_000).addingTimeInterval(2 * Maintenance.firstDelay))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func wakesWhoseSyncRemovedIndexedPhotosStillCountThePhotosTheyFinished() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // The sync removed eight indexed photos, then the pass embedded eight: the index's total is back where it began.
        let next = try await twoExpiredWakes(before: IndexProgress(total: 1040, embedded: 1000, failed: 0, located: 0), reporting: [
            .embedding(IndexProgress(total: 1032, embedded: 992, failed: 0, located: 0), photosPerSecond: 0),
            .embedding(IndexProgress(total: 1032, embedded: 1000, failed: 0, located: 0), photosPerSecond: 4),
        ])
        #expect(next.earliestBegin == Date(timeIntervalSinceReferenceDate: 800_000_000).addingTimeInterval(Maintenance.firstDelay))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func wakesTheSystemEndsAfterEmbeddingWhileTheyLabelCountTheirPhotos() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // The only batch saved before any throttled report; the expiry comes while categories are labelled.
        let next = try await twoExpiredWakes(reporting: [
            .embedding(IndexProgress(total: 40, embedded: 0, failed: 0, located: 0), photosPerSecond: 0),
            .ready(IndexProgress(total: 40, embedded: 8, failed: 0, located: 0)),
        ])
        #expect(next.earliestBegin == Date(timeIntervalSinceReferenceDate: 800_000_000).addingTimeInterval(Maintenance.firstDelay))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeThatCannotReadTheLibraryDefersAndKeepsTheIndex() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let config = try config(scheduler: scheduler)
        try await PhotoIndex(config: config).index()
        var locked = config
        let photos = try #require(config.photoLibrary as? SlowListing).base
        let sharing = SharingSource(id: photos.id, records: photos.records, images: photos.images)
        sharing.share(.withheld(.unreadable("The library is unavailable.")))
        locked.photoLibrary = sharing
        let index = PhotoIndex(config: locked)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        _ = await wake.completed()
        guard case .deferred = index.lastBackgroundPass?.outcome else { Issue.record("not deferred: \(String(describing: index.lastBackgroundPass))"); return }
        #expect(try committed(config).embedded == 16)
        #expect(scheduler.pending[task] != nil)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeThatCannotReadTheHostsChoiceChangesNothingAndAsksAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // A state file that exists and cannot be read, as before the first unlock.
        try FileManager.default.createDirectory(at: directory.appending(path: Maintenance.fileName), withIntermediateDirectories: true)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let index = PhotoIndex(config: try config(scheduler: scheduler))
        try index.registerBackgroundTasks()
        let wake = try #require(scheduler.wake(task))
        #expect(await wake.completed() == false)
        #expect(scheduler.cancelled.isEmpty)
        #expect(scheduler.pending[task] != nil)
        #expect(index.lastBackgroundPass == nil)
    }

    /// Launched before the first unlock, then opened: the host's choice and the last wake are read once the file can be.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aChoiceMadeOnceTheFileCanBeReadKeepsWhatTheLastWakeDid() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let earlier = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let before = PhotoIndex(config: try config(scheduler: earlier))
        try before.registerBackgroundTasks()
        try await before.setKeepsCurrent(true)
        #expect(await try #require(earlier.wake(task)).completed())
        let last = try #require(before.lastBackgroundPass)

        let file = directory.appending(path: Maintenance.fileName)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let relaunch = bundle + ".relaunch"
        let scheduler = ManualScheduler.permitting(relaunch + ".pool.maintenance", bundleIdentifier: relaunch)
        let index = PhotoIndex(config: try config(scheduler: scheduler))
        try index.registerBackgroundTasks()
        do throws(PhotoIndexError) {
            try await index.setKeepsCurrent(false)
            Issue.record("a choice was saved over a file that could not be read")
        } catch {
            #expect(error.code == "protected_data")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(Maintenance.stored(in: directory).last == last)
        // The setter first: it reads the file again itself before it saves.
        try await index.setKeepsCurrent(true)
        #expect(index.keepsCurrent)
        #expect(index.lastBackgroundPass == last)
        #expect(Maintenance.stored(in: directory).last == last)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aSecondDirectoryIsRefusedInsteadOfRegisteringTheAppsTaskTwice() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        try PhotoIndex(config: try config(scheduler: scheduler)).registerBackgroundTasks()
        let other = PhotoIndex(config: try config(scheduler: scheduler, in: "other"))
        do throws(PhotoIndexError) {
            try other.registerBackgroundTasks()
            Issue.record("registered the app's task for a second directory")
        } catch {
            #expect(error.code == "scheduling.registration_refused")
        }
        #expect(scheduler.registered == [task])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theAppBecomingActiveReconcilesWithoutPostponingTheWaitingWake() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches()
        let config = try config(count: 16, batches: batches, scheduler: scheduler)
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let asked = scheduler.submitted.count
        let maintenance = try index.maintenance()
        scheduler.activate()
        await maintenance.reconciled()
        #expect(try committed(config).embedded == 16)
        #expect(scheduler.submitted.count == asked)
        try await index.setKeepsCurrent(false)
        #expect(scheduler.pending[task] == nil)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func leavingTheAppMidPassStopsItAndFreesTheLockBeforeTheTimeIsGivenBack() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(count: 16, batches: batches, scheduler: scheduler))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        scheduler.activate()
        await batches.firstStarted()
        #expect(IndexLock.holder(for: index.writer.database) != nil)
        // Asked for before the pass took the lock; the system expires it when it is about to suspend the app.
        let time = try #require(scheduler.wrapUps.last)
        #expect(time.completions.isEmpty)
        time.expire()
        _ = await time.completed()
        #expect(IndexLock.holder(for: index.writer.database) == nil)
        #expect(!index.writer.isWriting)
        #expect(batches.count == 1)
        try await index.maintenance().reconciled()
        #expect(time.completions.count == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anActivationPassTheTimeEndsStartsNothingAfterIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(count: 16, batches: batches, scheduler: scheduler))
        let clock = Mutex(Date(timeIntervalSinceReferenceDate: 800_000_000))
        _ = Maintenance.shared(identifier: task, scheduler: scheduler, writer: index.writer, now: { clock.withLock { $0 } })
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let asked = scheduler.submitted.count
        // The waiting request is due by then, so an activation that went on would ask for the next.
        clock.withLock { $0 += 86_400 }
        scheduler.activate()
        await batches.firstStarted()
        try #require(scheduler.wrapUps.last).expire()
        try await index.maintenance().reconciled()
        #expect(scheduler.submitted.count == asked)
    }

    @Test(arguments: [false, true]) @available(macOS 26, iOS 26, visionOS 26, *)
    func timeThatExpiresWhileTheLibraryIsReadComesBackWithTheLockFree(holdsSharing: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(count: 16, scheduler: scheduler)
        let gate = HeldListing.Gate()
        config.photoLibrary = HeldListing(base: try #require(config.photoLibrary as? SlowListing).base, gate: gate, holdsSharing: holdsSharing)
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        scheduler.activate()
        await gate.started()
        let time = try #require(scheduler.wrapUps.last)
        time.expire()
        // The system gives a moment, not the rest of the listing: the time must come back while the listing still runs.
        let release = Task {
            try? await Task.sleep(for: .seconds(5))
            gate.release()
        }
        _ = await time.completed()
        #expect(!gate.isReleased)
        #expect(IndexLock.holder(for: index.writer.database) == nil)
        release.cancel()
        gate.release()
        try await index.maintenance().reconciled()
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aListingLeftBehindByAStopReadsNothingMoreFromTheLibrary() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(count: 16, scheduler: scheduler)
        let gate = HeldListing.Gate()
        config.photoLibrary = HeldListing(base: try #require(config.photoLibrary as? SlowListing).base, gate: gate)
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        scheduler.activate()
        await gate.started()
        try await index.setKeepsCurrent(false)
        gate.release()
        await gate.listed()
        // A read started after the stop would come right after the listing; give it room to show.
        try await Task.sleep(for: .milliseconds(200))
        #expect(gate.albumReads == 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassThatEndsInTheForegroundGivesItsWrapUpTimeBack() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let config = try config(count: 16, scheduler: scheduler)
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        scheduler.activate()
        try await index.maintenance().reconciled()
        #expect(try committed(config).embedded == 16)
        #expect(!scheduler.wrapUps.isEmpty && scheduler.wrapUps.allSatisfy { $0.completions.count == 1 })
        // Where the system gives no such time, the pass still runs.
        let given = scheduler.wrapUps.count
        scheduler.giveWrapUpTime(false)
        scheduler.activate()
        try await index.maintenance().reconciled()
        #expect(try committed(config).embedded == 16)
        #expect(scheduler.wrapUps.count == given)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func optingOutReturnsOnlyOnceTheWorkItStoppedHasEnded() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(count: 16, batches: batches, scheduler: scheduler))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let maintenance = try index.maintenance()
        scheduler.activate()
        await batches.firstStarted()
        try await index.setKeepsCurrent(false)
        #expect(!maintenance.isReconciling)
        #expect(scheduler.pending[task] == nil)
        #expect(index.writer.isWriting == false)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func readingTheStateOfAnotherDirectoryReservesNothing() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let foregroundOnly = PhotoIndex(config: try config(scheduler: scheduler, in: "foreground"))
        #expect(!foregroundOnly.keepsCurrent && foregroundOnly.lastBackgroundPass == nil)
        try PhotoIndex(config: try config(scheduler: scheduler)).registerBackgroundTasks()
        #expect(scheduler.registered == [task])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func twoWakesAtOnceRunOnePass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(count: 16, batches: batches, scheduler: scheduler))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let first = try #require(scheduler.wake(task))
        await batches.firstStarted()
        let second = try #require(scheduler.wake(task))
        #expect(await second.completed())
        #expect(first.completions.isEmpty)
        batches.release()
        #expect(await first.completed())
        #expect(batches.count == 2)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func optingOutCancelsOnlyPoolKitsRequest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let index = PhotoIndex(config: try config(scheduler: scheduler))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let hosts = MaintenanceRequest(identifier: "com.example.photos.refresh", earliestBegin: .now, requiresExternalPower: false)
        scheduler.addPending(hosts)
        try await index.setKeepsCurrent(false)
        #expect(!index.keepsCurrent)
        #expect(scheduler.pending == [hosts.identifier: hosts])
        #expect(scheduler.cancelled == [task])
        // Remembered across launches, and a wake after it does nothing.
        #expect(!PhotoIndex(config: try config(scheduler: scheduler)).keepsCurrent)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func photosOnlyInICloudStayPendingAndNeverAskForTheCharger() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let inICloud = Maintenance.backlogNeedingPower + 1
        var config = try config(count: inICloud, scheduler: scheduler)
        let library = DeviceAndCloudSource(base: try #require(config.photoLibrary as? SlowListing).base)
        config.photoLibrary = library
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        #expect(await wake.completed())
        let progress = try #require(index.lastBackgroundPass?.progress)
        #expect(progress.embedded == 0 && progress.failed == 0 && progress.remaining == inICloud)
        // Nothing a wake can read is left, so the next one runs on battery.
        #expect(scheduler.pending[task]?.requiresExternalPower == false)
        library.take("new")
        let next = try #require(scheduler.wake(task))
        #expect(await next.completed())
        #expect(try committed(config).embedded == 1)
        #expect(scheduler.pending[task]?.requiresExternalPower == false)
        // Asked from the foreground, the photos in iCloud come from there.
        #expect(try await index.index().embedded == inICloud)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeLowPowerModePausedLeavesThePhotosInICloudOffTheBacklog() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(count: Maintenance.backlogNeedingPower + 1, scheduler: scheduler)
        config.photoLibrary = DeviceAndCloudSource(base: try #require(config.photoLibrary as? SlowListing).base)
        let device = TestDevice()
        config.device = { device.conditions }
        config.deviceSampling = .zero
        config.power = .pauseOnLowPower
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        #expect(await try #require(scheduler.wake(task)).completed())
        #expect(scheduler.pending[task]?.requiresExternalPower == false)
        device.set { $0.isLowPowerModeEnabled = true }
        _ = await try #require(scheduler.wake(task)).completed()
        #expect(index.lastBackgroundPass?.outcome == .deferred(code: "paused.low_power"))
        #expect(scheduler.pending[task]?.requiresExternalPower == false)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeTheLimitStoppedLeavesThePhotosInICloudOffTheBacklog() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(count: Maintenance.backlogNeedingPower + 1, scheduler: scheduler)
        let library = DeviceAndCloudSource(base: try #require(config.photoLibrary as? SlowListing).base)
        config.photoLibrary = library
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        #expect(await try #require(scheduler.wake(task)).completed())
        // The oldest photos come first, so the wake stops after 8 of those in iCloud.
        for n in 0..<40 { library.take("new-\(n)") }
        config.indexOptions.limit = 8
        let limited = PhotoIndex(config: config)
        try limited.registerBackgroundTasks()
        _ = await try #require(scheduler.wake(task)).completed()
        #expect(scheduler.pending[task]?.requiresExternalPower == false)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFirstWakeTheLimitStoppedCountsThePhotosItFoundInICloud() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(count: Maintenance.backlogNeedingPower + 1, scheduler: scheduler)
        config.photoLibrary = DeviceAndCloudSource(base: try #require(config.photoLibrary as? SlowListing).base)
        config.indexOptions.limit = 100
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        _ = await try #require(scheduler.wake(task)).completed()
        #expect(try storedOffDevice() == 100)
        #expect(scheduler.pending[task]?.requiresExternalPower == false)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeWhoseLimitReachesEveryPendingPhotoCountsTheOnesInICloudExactly() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let count = Maintenance.backlogNeedingPower + 1
        var config = try config(count: count, scheduler: scheduler)
        let library = DeviceAndCloudSource(base: try #require(config.photoLibrary as? SlowListing).base)
        config.photoLibrary = library
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        _ = await try #require(scheduler.wake(task)).completed()
        #expect(try storedOffDevice() == count)
        library.download((0..<(count - 6)).map { "photo-\($0)" })
        config.indexOptions.limit = count
        try PhotoIndex(config: config).registerBackgroundTasks()
        _ = await try #require(scheduler.wake(task)).completed()
        #expect(try storedOffDevice() == 6)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func photosCountedInICloudThatALaterWakeIndexesLeaveTheCount() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let half = Maintenance.backlogNeedingPower + 1
        var config = try config(count: 2 * half, scheduler: scheduler)
        // The newest half is only in iCloud and comes first; the older half is on the device.
        let library = DeviceAndCloudSource(base: try #require(config.photoLibrary as? SlowListing).base, onDevice: Set((0..<half).map { "photo-\($0)" }))
        config.photoLibrary = library
        config.indexOptions.limit = half
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        _ = await try #require(scheduler.wake(task)).completed()
        #expect(try storedOffDevice() == half)
        #expect(scheduler.pending[task]?.requiresExternalPower == true)
        library.download((half..<(2 * half)).map { "photo-\($0)" })
        _ = await try #require(scheduler.wake(task)).completed()
        #expect(try storedOffDevice() == 0)
        #expect(scheduler.pending[task]?.requiresExternalPower == true)
    }

    private func storedOffDevice() throws -> Int? {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appending(path: Maintenance.fileName)))
        return (object as? [String: Any])?["offDevice"] as? Int
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func photosOnTheDeviceThatRanOutOfTimeStayOnTheBacklog() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(count: Maintenance.backlogNeedingPower + 1, scheduler: scheduler)
        config.photoLibrary = TimingOutSource(base: try #require(config.photoLibrary as? SlowListing).base)
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        _ = await wake.completed()
        #expect(try committed(config).remaining == Maintenance.backlogNeedingPower + 1)
        #expect(scheduler.pending[task]?.requiresExternalPower == true)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aBacklogOnTheDeviceWaitsForTheCharger() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        // Listed and never embedded: every photo stays left on the device.
        var config = try config(count: Maintenance.backlogNeedingPower + 1, scheduler: scheduler)
        config.makeEmbedding = { _ in FailingBackend() }
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        #expect(scheduler.submitted.last?.requiresExternalPower == false)
        let wake = try #require(scheduler.wake(task))
        #expect(await wake.completed() == false)
        #expect(scheduler.pending[task]?.requiresExternalPower == true)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPhotoThatCannotBeLoadedAtAllIsNotTakenOffTheBacklogTwice() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        // A library all on the device: the newest photo has no image, and the pass stops after 500.
        let count = 2 * Maintenance.backlogNeedingPower + 1
        var config = try config(count: count, scheduler: scheduler)
        var photos = try #require(config.photoLibrary as? SlowListing).base
        photos.images["photo-\(count - 1)"] = nil
        config.photoLibrary = photos
        config.indexOptions.limit = Maintenance.backlogNeedingPower
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        _ = await wake.completed()
        let progress = try committed(config)
        #expect(progress.failed == 1 && progress.remaining == Maintenance.backlogNeedingPower + 1)
        #expect(scheduler.pending[task]?.requiresExternalPower == true)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aBacklogFoundOnActivationKeepsTheWaitingWakesTime() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(count: Maintenance.backlogNeedingPower + 1, scheduler: scheduler)
        config.makeEmbedding = { _ in FailingBackend() }
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let waiting = try #require(scheduler.pending[task])
        #expect(!waiting.requiresExternalPower)
        let maintenance = try index.maintenance()
        scheduler.activate()
        await maintenance.reconciled()
        let replaced = try #require(scheduler.pending[task])
        #expect(replaced.requiresExternalPower)
        #expect(replaced.earliestBegin == waiting.earliestBegin)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func photosOnlyInICloudFoundOnActivationLeaveTheWaitingWakeOnBattery() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(count: Maintenance.backlogNeedingPower + 1, scheduler: scheduler)
        config.photoLibrary = DeviceAndCloudSource(base: try #require(config.photoLibrary as? SlowListing).base)
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let waiting = try #require(scheduler.pending[task])
        let maintenance = try index.maintenance()
        scheduler.activate()
        await maintenance.reconciled()
        #expect(try committed(config).remaining == Maintenance.backlogNeedingPower + 1)
        #expect(scheduler.pending[task] == waiting)
    }
}
