import CoreGraphics
import Foundation
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolSchedulingTesting
import PoolSources
import PoolSourcesTesting
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct FirstIndexTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-first-index-\(UUID().uuidString)")
    let bundle = "com.example.photos\(UUID().uuidString.prefix(8))"
    var prefix: String { bundle + ".pool.index" }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFirstIndexRunsAsTheSystemsTaskReportsProgressAndCompletes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        let config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .milliseconds(20), batches: .init()))
        let summary = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing your photos", subtitle: nil, through: processing)
        #expect(summary.embedded == 40)
        let task = try #require(processing.tasks.first)
        #expect(processing.tasks.count == 1)
        #expect(task.request.identifier.hasPrefix(prefix + ".") && task.request.title == "Indexing your photos")
        #expect(task.completions == [true])
        // The model's 30 steps count once the pass was seen waiting on it, and one step for the work after the embedding.
        let last = try #require(task.reports.last)
        #expect(last.completed == last.total && [41, 41 + IndexSteps.modelSteps].contains(last.total))
        #expect(task.reports.map(\.completed) == task.reports.map(\.completed).sorted())
        #expect(last.subtitle == PhotoIndex.progressLine(done: 40, of: 40))
        #expect(PhotoIndex.progressLine(done: 1200, of: 8000) == "\(1200.formatted()) / \(8000.formatted())")
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPausedFirstIndexNeitherFillsTheBarNorEndsAsFinished() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: .init()))
        config.photoLibrary = try CountingListing(config)
        // Paused once the library is listed, before the first photo, as heat paused the iPad.
        config.power = .custom { $0.remaining > 10 ? .pause : .run }
        let summary = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing)
        #expect(summary.paused == .byApp && summary.embedded == 0)
        let task = try #require(processing.tasks.first)
        #expect(task.completions == [false])
        #expect(!task.reports.isEmpty && !task.reports.contains { $0.completed >= $0.total })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theFirstReportAlreadyCountsTheLibrary() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: .init()))
        config.photoLibrary = try CountingListing(config)
        _ = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing)
        let task = try #require(processing.tasks.first)
        // Each photo is listed, saved, then embedded, with 30 steps for the model's wait and one to finish, known before the listing starts.
        #expect(task.reports.first?.total == 151)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theCountMovesWhileTheLibraryIsListed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: .init()))
        // Listing the photos is 68 of the library's first 40 steps.
        let steps: @Sendable (Int) -> Int = { $0 * 68 / 100 }
        config.photoLibrary = try CountingListing(config) { listed in
            await processing.tasks.first?.reported { $0.completed == steps(listed) }
        }
        _ = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing)
        let task = try #require(processing.tasks.first)
        // While the listing still runs, the bar already shows each step of it.
        #expect(Set(stride(from: 4, through: 40, by: 4).map(steps)).isSubset(of: Set(task.reports.map(\.completed))))
        #expect(task.reports.allSatisfy { $0.total == 151 })
        #expect(task.reports.last.map { [$0.completed, $0.total] } == [151, 151])
        #expect(task.reports.map(\.completed) == task.reports.map(\.completed).sorted())
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aLargeLibrarysSavesMoveTheBarBetweenItsListingAndItsEmbedding() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 2_500, backend: SlowBackend(delay: .zero, batches: .init()))
        config.photoLibrary = try CountingListing(config)
        _ = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing)
        let task = try #require(processing.tasks.first)
        let library = 2_500
        #expect(task.reports.contains { library < $0.completed && $0.completed < 2 * library })
        let all = 3 * library + IndexSteps.modelSteps + 1
        #expect(task.reports.allSatisfy { $0.total == all })
        #expect(task.reports.last.map { [$0.completed, $0.total] } == [all, all])
        #expect(task.reports.map(\.completed) == task.reports.map(\.completed).sorted())
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theModelLoadsWhileTheLibraryIsListed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches()
        var config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: batches))
        // The listing's last count waits for the model: a load that waited for the listing would never come.
        config.photoLibrary = try CountingListing(config) { listed in
            if listed == 40 { await batches.loaded() }
        }
        _ = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing)
        #expect(batches.loads == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aSecondLookWithNothingNewLoadsNoModel() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches()
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: batches))
        config.photoLibrary = try ChangedWhileListed(config)
        let summary = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing)
        #expect(summary.embedded == 16)
        #expect((config.photoLibrary as? ChangedWhileListed)?.listings == 2)
        #expect(batches.loads == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theAppsOwnSubtitleIsShownAsItIs() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        let config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        _ = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: "Almost there", through: processing)
        let task = try #require(processing.tasks.first)
        #expect(task.request.subtitle == "Almost there")
        #expect(task.reports.allSatisfy { $0.subtitle == "Almost there" })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func whenTheSystemHasNoRoomThePassRunsWhileTheAppIsOpen() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        processing.refuse(.tooManyPending)
        let config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        #expect(try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing).embedded == 16)
        #expect(processing.tasks.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func stoppingItFromTheSystemsProgressKeepsWhatWasSavedForTheNextCall() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: batches))
        let index = PhotoIndex(config: config)
        let pass = Task { try await index.indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing) }
        await batches.firstStarted()
        let task = try #require(processing.tasks.first)
        task.expire()
        await #expect(throws: PhotoIndexError.self) { try await pass.value }
        #expect(task.completions == [false])
        let saved = try committed(config).embedded
        #expect(try await index.index().embedded == 40 - saved)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFirstIndexQueuedBehindAWorkingRunKeepsTheSystemsBarMoving() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: batches))
        let index = PhotoIndex(config: config)
        // A pass the app started holds the index, as the launch's resumption does, until its first batch is let go.
        let running = Task { try await index.index() }
        await batches.firstStarted()
        let ticker = Ticker()
        let first = Task {
            try await index.indexContinuingInBackground(
                title: "Indexing", subtitle: nil, through: processing, ticks: ticker.next, stoppedAfterQuietTicks: 100)
        }
        for _ in 0..<3 { await ticker.tick() }
        let task = try #require(processing.tasks.first)
        // Beats while it waited, before its own pass reported anything.
        #expect(task.beats == [0, 0, 0])
        batches.release()
        _ = try await running.value
        let summary = try await first.value
        ticker.end()
        #expect(summary.paused == nil)
        #expect(task.completions == [true])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFirstIndexKeepsTheSystemsBarMovingThroughALongBatch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        // One batch that reports nothing while it runs, as one away from the app or waiting on iCloud does.
        let batches = SlowBackend.Batches(held: true)
        let config = try writerConfig(directory: directory, count: 8, backend: SlowBackend(delay: .zero, batches: batches))
        let ticker = Ticker()
        let pass = Task {
            try await PhotoIndex(config: config).indexContinuingInBackground(
                title: "Indexing", subtitle: nil, through: processing, ticks: ticker.next, stoppedAfterQuietTicks: 100)
        }
        await batches.firstStarted()
        for _ in 0..<5 { await ticker.tick() }
        let task = try #require(processing.tasks.first)
        #expect(task.beats.count == 5)
        batches.release()
        let summary = try await pass.value
        ticker.end()
        #expect(summary.embedded == 8)
        #expect(task.completions == [true])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aStuckFirstIndexEndsItsOwnTaskBeforeTheSystemDoes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        // The first batches never end and nothing else runs: no run reports anything.
        let batches = SlowBackend.Batches(held: true)
        let config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: batches))
        let ticker = Ticker()
        let pass = Task {
            try await PhotoIndex(config: config).indexContinuingInBackground(
                title: "Indexing", subtitle: nil, through: processing, ticks: ticker.next, stoppedAfterQuietTicks: 3)
        }
        await batches.firstStarted()
        let ticking = Task { while !ticker.ended { await ticker.tick() } }
        let result = await stopped(pass, ticker: ticker)
        await ticking.value
        guard case .failure(let error as PhotoIndexError)? = result else { Issue.record("ended with \(String(describing: result))"); return }
        #expect(error.isCancellation)
        // Ended by PoolKit as not finished, which the system shows no failure for; the system never expired it.
        #expect(try #require(processing.tasks.first).completions == [false])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFirstIndexHearsEachICloudPhotoBetweenItsBatches() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        let ticker = Ticker()
        var config = try writerConfig(directory: directory, count: 5, backend: SlowBackend(delay: .zero, batches: .init()))
        // Five iCloud photos fetched one at a time, a tick while each loads, and only one batch at the end: three quiet ticks would stop it.
        config.photoLibrary = try SlowCloudSource(config) { await ticker.tick() }
        config.indexOptions.localWorkers = 1
        config.indexOptions.remoteWorkers = 1
        let summary = try await PhotoIndex(config: config).indexContinuingInBackground(
            title: "Indexing", subtitle: nil, through: processing, ticks: ticker.next, stoppedAfterQuietTicks: 3)
        ticker.end()
        #expect(summary.embedded == 5)
        let task = try #require(processing.tasks.first)
        #expect(task.beats.count == 5)
        #expect(task.completions == [true])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aModelLoadThatNeverEndsIsStoppedAfterTheQuietLimit() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 8, backend: SlowBackend(delay: .zero, batches: .init()))
        let stuck = StuckLoad(base: SlowBackend(delay: .zero, batches: .init()))
        config.makeEmbedding = { _ in stuck }
        let ticker = Ticker()
        let pass = Task {
            try await PhotoIndex(config: config).indexContinuingInBackground(
                title: "Indexing", subtitle: nil, through: processing, ticks: ticker.next, stoppedAfterQuietTicks: 3)
        }
        // A tick after each report: the model's wait reports the same status every second, which is not work.
        let ticking = Task {
            var seen = 0
            while !ticker.ended {
                let reports = processing.tasks.first?.reports.count ?? 0
                guard reports > seen else { try? await Task.sleep(for: .milliseconds(20)); continue }
                seen = reports
                await ticker.tick()
            }
        }
        let result = await stopped(pass, ticker: ticker)
        await ticking.value
        guard case .failure(let error as PhotoIndexError)? = result else { Issue.record("ended with \(String(describing: result))"); return }
        #expect(error.isCancellation)
        #expect(try #require(processing.tasks.first).completions == [false])
    }

    /// The pass's result once it ends by itself, or nil when only a stop from outside, long after, would end it.
    private func stopped(_ pass: Task<IndexSummary, any Error>, ticker: Ticker) async -> Result<IndexSummary, any Error>? {
        let outside = Task {
            guard (try? await Task.sleep(for: .seconds(20))) != nil else { return false }
            pass.cancel()
            return true
        }
        let result = await pass.result
        outside.cancel()
        ticker.end()
        return await outside.value ? nil : result
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theBarKeepsRoomForTheStepsAfterTheEmbedding() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing.permitting(prefix: prefix, bundleIdentifier: bundle)
        // Batches slower than the report's throttle, so the last one reports every photo embedded.
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .milliseconds(300), batches: .init()))
        config.indexOptions.encoders = 1
        _ = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing)
        let task = try #require(processing.tasks.first)
        #expect(task.reports.contains { $0.subtitle == PhotoIndex.progressLine(done: 16, of: 16) })
        // Categories and the rest still run after the last batch: only the pass's end fills the bar.
        #expect(task.reports.dropLast().allSatisfy { $0.completed < $0.total })
        #expect(task.reports.last.map { $0.completed == $0.total } == true)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aMissingInfoPlistEntryIsNamed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let processing = ManualContinuedProcessing(bundleIdentifier: bundle, info: [:])
        let config = try writerConfig(directory: directory, count: 4, backend: SlowBackend(delay: .zero, batches: .init()))
        do throws(PhotoIndexError) {
            _ = try await PhotoIndex(config: config).indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing)
            Issue.record("indexed without the Info.plist entry")
        } catch {
            guard case .scheduling(.missingInfoPlistEntry(let key, let value)) = error else { Issue.record("\(error)"); return }
            #expect(key == "BGTaskSchedulerPermittedIdentifiers" && value == prefix + ".*")
        }
    }
}

/// The test library as a source that counts its listing, four photos at a time, calling `step` after each count.
struct CountingListing: CountedListing {
    let base: InMemoryAssetSource
    var step: @Sendable (Int) async -> Void = { _ in }

    init(_ config: PoolConfig, step: @escaping @Sendable (Int) async -> Void = { _ in }) throws {
        base = try #require((config.photoLibrary as? SlowListing)?.base)
        self.step = step
    }

    var id: String { base.id }
    func requireAccess() throws(SourceError) { try base.requireAccess() }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func listingCount() async -> Int { base.records.count }

    func assets(reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void) async throws(SourceError) -> [PhotoRecord] {
        for count in stride(from: 4, through: base.records.count, by: 4) {
            listed(count)
            await step(count)
        }
        return try await base.assets()
    }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }
}

/// The test library as a source that changes while its first listing runs, as Photos does when a photo is saved meanwhile.
final class ChangedWhileListed: AssetSource {
    let base: InMemoryAssetSource
    private let state = Mutex((revision: 0, listings: 0))

    init(_ config: PoolConfig) throws {
        base = try #require((config.photoLibrary as? SlowListing)?.base)
    }

    var id: String { base.id }
    var changeRevision: Int { state.withLock { $0.revision } }
    var listings: Int { state.withLock { $0.listings } }
    func requireAccess() throws(SourceError) { try base.requireAccess() }

    func assets() async throws(SourceError) -> [PhotoRecord] {
        state.withLock { state in
            state.listings += 1
            if state.listings == 1 { state.revision += 1 }
        }
        return try await base.assets()
    }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }
}

/// The test library with every photo only in iCloud, each fetched once `loading` returns.
struct SlowCloudSource: AssetSource {
    let base: InMemoryAssetSource
    let loading: @Sendable () async -> Void

    init(_ config: PoolConfig, loading: @escaping @Sendable () async -> Void) throws {
        base = try #require((config.photoLibrary as? SlowListing)?.base)
        self.loading = loading
    }

    var id: String { base.id }
    var hasRemoteStore: Bool { true }
    var hasRemoteLane: Bool { true }
    func requireAccess() throws(SourceError) { try base.requireAccess() }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }

    func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage? {
        guard lane == .remote else { return nil }
        await loading()
        return try? await base.image(for: asset, longSide: side)
    }
}

/// Ticks a first index's quiet count by hand: `tick()` lets one tick through and returns once the loop has handled
/// it, or once the ticker has ended. A cancelled tick, or a cancelled loop, ends it.
final class Ticker: Sendable {
    private struct State {
        var ended = false
        var asking: CheckedContinuation<Bool, Never>?
        var queued: [CheckedContinuation<Void, Never>] = []
        var handling: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var ended: Bool { state.withLock { $0.ended } }

    func tick() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (tick: CheckedContinuation<Void, Never>) in
                let (asking, now) = state.withLock { state -> (CheckedContinuation<Bool, Never>?, Bool) in
                    if state.ended { return (nil, true) }
                    guard let asking = state.asking else {
                        state.queued.append(tick)
                        return (nil, false)
                    }
                    state.asking = nil
                    state.handling.append(tick)
                    return (asking, false)
                }
                if now { tick.resume() }
                asking?.resume(returning: true)
            }
        } onCancel: {
            end()
        }
    }

    /// The loop's next tick; the one before it is handled by the time it asks.
    @Sendable func next() async -> Bool {
        let handled = state.withLock { state in
            defer { state.handling = [] }
            return state.handling
        }
        for tick in handled { tick.resume() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (asking: CheckedContinuation<Bool, Never>) in
                let answer = state.withLock { state -> Bool? in
                    if state.ended { return false }
                    guard !state.queued.isEmpty else {
                        state.asking = asking
                        return nil
                    }
                    state.handling.append(state.queued.removeFirst())
                    return true
                }
                if let answer { asking.resume(returning: answer) }
            }
        } onCancel: {
            end()
        }
    }

    func end() {
        let (asking, waiting) = state.withLock { state in
            state.ended = true
            defer {
                state.asking = nil
                state.queued = []
                state.handling = []
            }
            return (state.asking, state.queued + state.handling)
        }
        asking?.resume(returning: false)
        for tick in waiting { tick.resume() }
    }
}

/// A model whose load does not end until its pass is stopped.
struct StuckLoad: EmbeddingBackend {
    let base: SlowBackend

    var imageSide: CGFloat { base.imageSide }
    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        try? await Task.sleep(for: .seconds(3600))
        return try await base.imageEncoder(units)
    }
    func embed(text: String) async throws(ModelError) -> [Float] { try await base.embed(text: text) }
}
