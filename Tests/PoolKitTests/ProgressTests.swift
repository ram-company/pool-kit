import Foundation
@_spi(PoolCLI) @testable import PoolKit
import Observation
import Synchronization
import Testing

@Suite struct ProgressTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-progress-\(UUID().uuidString)")

    /// A config of fakes whose installer is `install`.
    @available(macOS 26, iOS 26, visionOS 26, *)
    private func config(
        install: @escaping @Sendable (_ progress: @escaping @Sendable (Int64, Int64) -> Void) async throws(PhotoIndexError) -> Void,
    ) throws -> PoolConfig {
        var config = try writerConfig(directory: directory, count: 2, backend: SlowBackend(delay: .zero, batches: .init()))
        config.installMissing = { _, _, progress throws(PhotoIndexError) in try await install(progress) }
        return config
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func whatTheIndexHoldsIsReadFromDiskBeforeAnyPassOfThisIndex() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try writerConfig(directory: directory, count: 12, backend: SlowBackend(delay: .zero, batches: .init()))
        let before = try await PhotoIndex(config: config).progress()
        #expect((before.total, before.embedded) == (0, 0))

        try await PhotoIndex(config: config).index()
        let after = try await PhotoIndex(config: config).progress()
        #expect((after.total, after.embedded, after.isComplete) == (12, 12, true))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func statusIsIdleBeforeAPassFollowsItForEveryIndexOfTheDirectoryAndEndsReady() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try writerConfig(directory: directory, count: 20, backend: SlowBackend(delay: .zero, batches: .init()))
        let index = PhotoIndex(config: config)
        let other = PhotoIndex(config: config)
        #expect(index.status == .idle)
        // What a change handler reads is the new value, so a view that redraws then never shows the old one.
        let heard = Mutex<IndexStatus?>(nil)
        let onMain = Mutex(true)
        withObservationTracking { _ = other.status } onChange: { heard.withLock { $0 = other.status } }
        // Registering again in the handler follows the changes, up to the last.
        let followed = Mutex<[IndexStatus]>([])
        @Sendable func follow() {
            let status = withObservationTracking { other.status } onChange: {
                if !Thread.isMainThread { onMain.withLock { $0 = false } }
                follow()
            }
            followed.withLock { $0.append(status) }
        }
        follow()
        let summary = try await index.index()
        await mainThreadCaughtUp()
        #expect(heard.withLock { $0 } != nil && heard.withLock { $0 } != .idle)
        #expect(index.status == .ready(summary.progress))
        #expect(followed.withLock { $0.first } == .idle && followed.withLock { $0.last } == .ready(summary.progress))
        #expect(onMain.withLock { $0 })
        #expect(other.status == index.status)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCancelledPassPutsBackTheStatusFromBeforeIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let done = try await PhotoIndex(config: writerConfig(directory: directory, count: 4, backend: SlowBackend(delay: .zero, batches: .init()))).index()
        let batches = SlowBackend.Batches(held: true)
        let held = PhotoIndex(config: try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: batches)))
        let pass = Task { try await held.index() }
        await batches.firstStarted()
        pass.cancel()
        _ = await pass.result
        #expect(held.status == .ready(done.progress))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theDownloadIsNotStartedThenFollowsTheInstallersBytesAndEndsDone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let seen = Mutex<[ModelDownload]>([])
        // A second index of the directory reads the same download.
        let watcher = PhotoIndex(config: try writerConfig(directory: directory, count: 1, backend: SlowBackend(delay: .zero, batches: .init())))
        let index = PhotoIndex(config: try config { progress in
            seen.withLock { $0.append(watcher.modelDownload) }
            for (done, total) in [(0, 100), (50, 100), (40, 100), (100, 100)] as [(Int64, Int64)] {
                progress(done, total)
                seen.withLock { $0.append(watcher.modelDownload) }
            }
        })
        #expect(watcher.modelDownload == .notStarted && watcher.modelDownload.fractionCompleted == 0)
        let changed = Mutex(false)
        withObservationTracking { _ = watcher.modelDownload } onChange: { changed.withLock { $0 = true } }
        try await index.prepare()
        await mainThreadCaughtUp()
        #expect(changed.withLock { $0 })
        #expect(seen.withLock { $0 } == [
            .checking, .downloading(completedBytes: 0, totalBytes: 100), .downloading(completedBytes: 50, totalBytes: 100),
            .downloading(completedBytes: 50, totalBytes: 100), .downloading(completedBytes: 100, totalBytes: 100),
        ])
        #expect(seen.withLock { $0[2].fractionCompleted } == 0.5)
        #expect(index.modelDownload == .done(totalBytes: 100))
        #expect(index.modelDownload.fractionCompleted == 1 && index.modelDownload.completedBytes == 100)
        // Again with everything there: it stays done.
        try await index.prepare()
        #expect(index.modelDownload == .done(totalBytes: 100))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func nothingToFetchIgnoresReportsThatAreNoDownloadAndAFailureGoesBackToNotStarted() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fails = Mutex(false)
        let index = PhotoIndex(config: try config { progress throws(PhotoIndexError) in
            for (done, total) in [(-1, 0), (5, 0), (0, 0), (11, 10)] as [(Int64, Int64)] { progress(done, total) }
            if fails.withLock({ $0 }) { throw .model(.downloadFailed("offline")) }
        })
        try await index.prepare()
        #expect(index.modelDownload == .nothingToFetch && index.modelDownload.fractionCompleted == 1)
        #expect(index.modelDownload.totalBytes == nil)
        fails.withLock { $0 = true }
        await #expect(throws: PhotoIndexError.self) { try await index.prepare() }
        #expect(index.modelDownload == .notStarted)

        var none = index.config
        none.installMissing = nil
        try await PhotoIndex(config: none).prepare()
        #expect(index.modelDownload == .nothingToFetch)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anInstallerThatReportsOnlyItsEndStillEndsDone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config { progress in progress(10, 10) })
        try await index.prepare()
        #expect(index.modelDownload == .done(totalBytes: 10))
    }

    @Test func aDownloadUnderWayWaitsForANetworkWhileItsDownloaderSaysSoAndEndsDone() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "poolkit-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let installation = ModelInstallation(directory: folder)
        let network = AsyncStream.makeStream(of: Bool.self)
        let reports = AsyncStream.makeStream(of: ModelDownload.self)
        let seen = Mutex<[ModelDownload]>([])
        try await installation.install(report: { download in
            seen.withLock { $0.append(download) }
            reports.continuation.yield(download)
        }, network: { network.stream }) { progress in
            var heard = reports.stream.makeAsyncIterator()
            _ = await heard.next()
            progress(0, 100)
            _ = await heard.next()
            network.continuation.yield(true)
            _ = await heard.next()
            progress(30, 100)
            network.continuation.yield(false)
            _ = await heard.next()
            _ = await heard.next()
            network.continuation.yield(true)
            _ = await heard.next()
        }
        #expect(seen.withLock { $0 } == [
            .checking, .downloading(completedBytes: 0, totalBytes: 100), .waitingForNetwork(completedBytes: 0, totalBytes: 100),
            .waitingForNetwork(completedBytes: 30, totalBytes: 100), .downloading(completedBytes: 30, totalBytes: 100),
            .waitingForNetwork(completedBytes: 30, totalBytes: 100), .done(totalBytes: 100),
        ])
        #expect(ModelDownload.waitingForNetwork(completedBytes: 30, totalBytes: 100).fractionCompleted == 0.3)
    }

    @Test func onlyADownloadUnderWayWaitsForANetwork() {
        for state in [ModelDownload.notStarted, .checking, .nothingToFetch, .done(totalBytes: 9)] {
            #expect(state.after(.network(waiting: true)) == state)
        }
        let waiting = ModelDownload.waitingForNetwork(completedBytes: 1, totalBytes: 9)
        #expect(waiting.after(.network(waiting: true)) == waiting)
        #expect(waiting.after(.reported(done: 4, total: 10)) == .waitingForNetwork(completedBytes: 4, totalBytes: 10))
        #expect(waiting.after(.failed) == .notStarted)
        #expect(ModelDownload.downloading(completedBytes: 1, totalBytes: 9).after(.network(waiting: false)) == .downloading(completedBytes: 1, totalBytes: 9))
    }

    @Test func aProgressClosureHeardAfterTheInstallEndedChangesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "poolkit-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let installation = ModelInstallation(directory: folder)
        let kept = Mutex<ModelInstallation.Progress?>(nil)
        let reports = Mutex<[ModelDownload]>([])
        // The end's own report is the latest moment the turn could still be open.
        try await installation.install(report: { download in
            reports.withLock { $0.append(download) }
            if case .done = download { kept.withLock { $0 }?(50, 100) }
        }) { progress in
            kept.withLock { $0 = progress }
            progress(0, 100)
        }
        kept.withLock { $0 }?(60, 100)
        #expect(installation.download == .done(totalBytes: 100))
        #expect(reports.withLock { $0 } == [.checking, .downloading(completedBytes: 0, totalBytes: 100), .done(totalBytes: 100)])
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func installsOfOneDirectoryNeverOverlapAndOneCancelledInTheQueueLeavesIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "poolkit-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let installation = ModelInstallation(directory: folder)
        let running = Mutex(0)
        let overlapped = Mutex(false)
        let calls = Mutex(0)
        let gate = AsyncStream.makeStream(of: Void.self)
        let holding = AsyncStream.makeStream(of: Void.self)
        @Sendable func install(_ progress: ModelInstallation.Progress) async {
            let call = calls.withLock { $0 += 1; return $0 }
            running.withLock { running in
                running += 1
                if running > 1 { overlapped.withLock { $0 = true } }
            }
            progress(10, 100)
            if call == 1 {
                holding.continuation.yield()
                for await _ in gate.stream { break }
            }
            running.withLock { $0 -= 1 }
        }
        func prepare() -> Task<Void, any Error> {
            Task { @MainActor in try await installation.install(report: { _ in }) { progress in await install(progress) } }
        }
        let first = prepare()
        for await _ in holding.stream { break }
        // Each task runs on the main actor until it waits for its turn, before the next job there starts
        // (`install` is nonisolated(nonsending) under the package's strict settings).
        let waiting = prepare()
        let second = prepare()
        let third = prepare()
        await Task { @MainActor in }.value
        #expect(!overlapped.withLock { $0 } && calls.withLock { $0 } == 1)
        waiting.cancel()
        let thrown = await waiting.result
        guard case .failure(let error) = thrown, case .model(.cancelled)? = error as? PhotoIndexError else {
            Issue.record("a cancelled waiting install returned \(thrown)")
            return
        }
        #expect(installation.download == .downloading(completedBytes: 10, totalBytes: 100))
        gate.continuation.yield()
        try await first.value
        try await second.value
        try await third.value
        #expect(calls.withLock { $0 } == 3)
        #expect(!overlapped.withLock { $0 })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCancellationHandlerThatReadsTheStatusDoesNotDeadlockTheWriter() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 8, backend: SlowBackend(delay: .zero, batches: .init()))
        let started = AsyncStream.makeStream(of: Void.self)
        config.makeEmbedding = { [directory] _ in StatusReadingBackend(directory: directory, started: started.continuation) }
        let pass = Task { try await PhotoIndex(config: config).index() }
        for await _ in started.stream { break }
        pass.cancel()
        let result = await pass.result
        #expect(isStopped(result), "stopped with \(result)")
    }

    @Test func aPassCountsEachPhotoAsItIsListedSavedAndEmbedded() {
        func bar(_ steps: inout IndexSteps, _ status: IndexStatus) -> [Int]? { steps.after(status).map { [$0.completed, $0.total] } }
        var steps = IndexSteps()
        // A hundred photos: a hundred steps to list them, a hundred to save them, 30 for the model's wait, a hundred to embed.
        #expect(steps.after(.readingLibrary(nil)) == nil)
        #expect(bar(&steps, .readingLibrary(IndexProgress(total: 100, embedded: 40, failed: 0, located: 0))) == [27, 330])
        #expect(bar(&steps, .readingLibrary(IndexProgress(total: 100, embedded: 100, failed: 0, located: 0))) == [68, 330])
        // The people, the albums and the faces Photos names take the rest of the listing's hundred: 5, 22 and 5.
        #expect(bar(&steps, .listingLibrary(.people)) == [68, 330])
        #expect(bar(&steps, .listingLibrary(.albums)) == [73, 330])
        #expect(bar(&steps, .listingLibrary(.namedFaces)) == [95, 330])
        // Saving the photos takes 56 of the second hundred, their albums 14, the events 23 and the places 7.
        #expect(bar(&steps, .savingLibrary(.photos, done: 50, total: 100)) == [128, 330])
        #expect(steps.after(.savingLibrary(.albums, done: 0, total: 0)) == nil)
        #expect(bar(&steps, .savingLibrary(.albums, done: 10, total: 20)) == [163, 330])
        #expect(bar(&steps, .savingLibrary(.events, done: 200, total: 200)) == [193, 330])
        #expect(bar(&steps, .savingLibrary(.places, done: 3, total: 3)) == [200, 330])
        // Each second the pass still waits on the model is one more step, short of the embedding's start.
        #expect(bar(&steps, .loadingModel) == [201, 330])
        #expect(bar(&steps, .loadingModel) == [202, 330])
        for _ in 0..<100 { _ = steps.after(.loadingModel) }
        #expect(bar(&steps, .loadingModel) == [229, 330])
        let done = IndexProgress(total: 100, embedded: 99, failed: 1, located: 0)
        #expect(bar(&steps, .embedding(IndexProgress(total: 100, embedded: 0, failed: 0, located: 0), photosPerSecond: 1)) == [230, 330])
        #expect(bar(&steps, .embedding(done, photosPerSecond: 1)) == [330, 330])
        // A second look at a library that changed, after the embedding started, moves nothing.
        #expect(steps.after(.readingLibrary(IndexProgress(total: 117, embedded: 0, failed: 0, located: 0))) == nil)
        #expect(steps.after(.listingLibrary(.albums)) == nil)
        #expect(steps.after(.savingLibrary(.photos, done: 0, total: 117)) == nil)
        #expect(steps.after(.loadingModel) == nil)
        #expect(steps.after(.ready(done)) == nil)
        // A second source's listing after the first one's save never moves the bar back.
        var two = IndexSteps()
        _ = two.after(.savingLibrary(.photos, done: 0, total: 0))
        #expect(bar(&two, .readingLibrary(IndexProgress(total: 100, embedded: 50, failed: 0, located: 0))) == [34, 330])
        #expect(bar(&two, .savingLibrary(.events, done: 2, total: 2)) == [193, 330])
        #expect(bar(&two, .readingLibrary(IndexProgress(total: 100, embedded: 60, failed: 0, located: 0))) == [193, 330])
        var uncounted = IndexSteps()
        #expect(uncounted.after(.listingLibrary(.people)) == nil)
        #expect(bar(&uncounted, .embedding(IndexProgress(total: 16, embedded: 0, failed: 0, located: 0), photosPerSecond: 0)) == [0, 16])
        #expect(uncounted.after(.embedding(IndexProgress(total: 0, embedded: 0, failed: 0, located: 0), photosPerSecond: 0)) == nil)
        // A first index embeds while its library is still listed: the bar goes on from the steps it had counted, and never jumps past the listing.
        var early = IndexSteps()
        #expect(bar(&early, .readingLibrary(IndexProgress(total: 100, embedded: 0, failed: 0, located: 0))) == [0, 330])
        #expect(bar(&early, .readingLibrary(IndexProgress(total: 100, embedded: 10, failed: 0, located: 0))) == [6, 330])
        #expect(bar(&early, .embedding(IndexProgress(total: 100, embedded: 0, failed: 0, located: 0), photosPerSecond: 0)) == [6, 106])
        #expect(bar(&early, .embedding(IndexProgress(total: 100, embedded: 100, failed: 0, located: 0), photosPerSecond: 0)) == [106, 106])
        // A pass that counted no library, as one that reads only the library's changes, still moves through the model's wait.
        var waiting = IndexSteps()
        #expect(bar(&waiting, .loadingModel) == [1, 30])
        #expect(bar(&waiting, .loadingModel) == [2, 30])
        #expect(bar(&waiting, .embedding(IndexProgress(total: 16, embedded: 0, failed: 0, located: 0), photosPerSecond: 0)) == [30, 46])
        #expect(bar(&waiting, .embedding(IndexProgress(total: 16, embedded: 16, failed: 0, located: 0), photosPerSecond: 0)) == [46, 46])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theListingCountsAheadOnlyWhenTheSourceCan() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 12, backend: SlowBackend(delay: .zero, batches: .init()))
        let uncounted = Mutex<[IndexStatus]>([])
        _ = try await PhotoIndex(config: config).index(options: config.indexOptions, origin: .app) { status in uncounted.withLock { $0.append(status) } }
        #expect(uncounted.withLock { $0 }.contains(.readingLibrary(nil)))
        #expect(!uncounted.withLock { $0 }.contains { if case .readingLibrary(_?) = $0 { true } else { false } })

        config = try writerConfig(directory: directory.appending(path: "counted"), count: 12, backend: SlowBackend(delay: .zero, batches: .init()))
        let heard = Heard<IndexProgress>()
        config.photoLibrary = try CountingListing(config) { listed in await heard.heard { $0.embedded == listed } }
        _ = try await PhotoIndex(config: config).index(options: config.indexOptions, origin: .app) { status in
            if case .readingLibrary(let listing?) = status { heard.append(listing) }
        }
        let remaining = heard.values.map(\.remaining)
        #expect(heard.values.allSatisfy { $0.total == 12 })
        #expect(remaining == remaining.sorted(by: >) && [8, 4, 0].allSatisfy(remaining.contains) && remaining.last == 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassSendsTheSavesBatchesToItsWatchers() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 2_500, backend: SlowBackend(delay: .zero, batches: .init()))
        config.photoLibrary = try CountingListing(config)
        let heard = Mutex<[IndexStatus]>([])
        _ = try await PhotoIndex(config: config).index(options: config.indexOptions, origin: .app) { status in heard.withLock { $0.append(status) } }
        let statuses = heard.withLock { $0 }
        let saving = statuses.compactMap { status -> (step: LibraryStep, done: Int, total: Int)? in
            if case .savingLibrary(let step, let done, let total) = status { (step, done, total) } else { nil }
        }
        // A watcher that falls behind hears only the newest status, so these are some of the store's batches.
        // The photos' save counts its commit as a row; naming places counts its one save when no photo is located.
        let batches = Set(stride(from: 0, through: 5_000, by: 1_000)).union([1, 2_500, 2_501])
        #expect(!saving.isEmpty && saving.allSatisfy { batches.contains($0.done) && [0, 1, 2_500, 2_501, 5_000].contains($0.total) })
        var steps = IndexSteps()
        let bar = statuses.compactMap { steps.after($0)?.completed }
        #expect(bar == bar.sorted())
    }

    @Test func aListingStatusKeepsItsCountThroughJSON() throws {
        for status in [
            IndexStatus.readingLibrary(nil), .readingLibrary(IndexProgress(total: 12, embedded: 4, failed: 0, located: 0)),
            .listingLibrary(.namedFaces), .savingLibrary(.albums, done: 3, total: 9), .savingLibrary(.places, done: 1, total: 2),
        ] {
            #expect(try JSONDecoder().decode(IndexStatus.self, from: JSONEncoder().encode(status)) == status)
        }
    }

    #if compiler(>=6.4) && canImport(Foundation, _version: 5027)
    @Test @available(macOS 27, iOS 27, visionOS 27, *) func aSubprogressOfPrepareCountsTheBytesAndFinishes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let parent = ProgressManager(totalCount: 2)
        let midway = Mutex<Double?>(nil)
        let index = PhotoIndex(config: try config { progress in
            progress(50, 100)
            midway.withLock { $0 = parent.fractionCompleted }
            progress(100, 100)
        })
        try await index.prepare(progress: parent.subprogress(assigningCount: 1))
        #expect(midway.withLock { $0 } == 0.25)
        #expect(parent.fractionCompleted == 0.5)
        #expect(index.modelDownload == .done(totalBytes: 100))
    }

    @Test(.timeLimit(.minutes(1))) @available(macOS 27, iOS 27, visionOS 27, *) func aSubprogressOfIndexMovesWhileTheLibraryIsListed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: .init()))
        let parent = ProgressManager(totalCount: 1)
        let fractions = Mutex<[Double]>([])
        // Each photo is listed, saved and embedded, with the model's 30 steps and one unit more for what comes after: 151 in all.
        // Listing the photos is 68 of the first 40.
        let steps: @Sendable (Int) -> Double = { Double($0 * 68 / 100) }
        config.photoLibrary = try CountingListing(config) { listed in
            // Polled: the pass moves `parent` from its own task, and an observer never hears a change made between its read and its registration.
            while !Task.isCancelled, abs(parent.fractionCompleted * 151 - steps(listed)) >= 0.001 { try? await Task.sleep(for: .milliseconds(1)) }
            fractions.withLock { $0.append(parent.fractionCompleted) }
        }
        try await PhotoIndex(config: config).index(progress: parent.subprogress(assigningCount: 1))
        #expect(fractions.withLock { $0 }.map { ($0 * 151).rounded() } == stride(from: 4, through: 40, by: 4).map(steps))
        #expect(parent.isFinished)
    }

    @Test @available(macOS 27, iOS 27, visionOS 27, *) func aSubprogressOfIndexFinishesWhenTheCallReturnsAlsoWithNothingToEmbed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try writerConfig(directory: directory, count: 20, backend: SlowBackend(delay: .zero, batches: .init())))
        let parent = ProgressManager(totalCount: 1)
        try await index.index(progress: parent.subprogress(assigningCount: 1))
        #expect(parent.isFinished)
        let again = ProgressManager(totalCount: 1)
        try await index.index(progress: again.subprogress(assigningCount: 1))
        #expect(again.isFinished)
    }

    #endif
}

/// What a pass told a watcher, in order, and a way to wait for one of it.
final class Heard<Value: Sendable>: Sendable {
    private let state = Mutex<(values: [Value], waiting: [(matches: @Sendable (Value) -> Bool, continuation: CheckedContinuation<Void, Never>)])>(([], []))

    var values: [Value] { state.withLock { $0.values } }

    func append(_ value: Value) {
        let met = state.withLock { state in
            state.values.append(value)
            let met = state.waiting.filter { $0.matches(value) }
            state.waiting.removeAll { $0.matches(value) }
            return met
        }
        for waiter in met { waiter.continuation.resume() }
    }

    /// Returns once a value that `matches` was heard, at once when one already was.
    func heard(where matches: @escaping @Sendable (Value) -> Bool) async {
        await withCheckedContinuation { continuation in
            let met = state.withLock { state in
                if state.values.contains(where: matches) { return true }
                state.waiting.append((matches, continuation))
                return false
            }
            if met { continuation.resume() }
        }
    }
}
