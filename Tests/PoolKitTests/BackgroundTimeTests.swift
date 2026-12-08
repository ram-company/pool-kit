import Foundation
@_spi(PoolCLI) import PoolFaceGrouping
import PoolFaces
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolSchedulingTesting
import Synchronization
import Testing

/// A pass runs on the one thing that keeps the app running in the background: only that one stops it, and the
/// writer lets go of the index the moment it does.
@Suite(.timeLimit(.minutes(1))) struct BackgroundTimeTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-background-time-\(UUID().uuidString)")
    let bundle = "com.example.photos\(UUID().uuidString.prefix(8))"
    var maintenanceTask: String { bundle + ".pool.maintenance" }

    @available(macOS 26, iOS 26, visionOS 26, *)
    private func config(scheduler: ManualScheduler, batches: SlowBackend.Batches) throws -> PoolConfig {
        var config = try writerConfig(directory: directory, count: 40, backend: SlowBackend(delay: .zero, batches: batches))
        config.scheduler = scheduler
        return config
    }

    /// UIKit takes its time back about 26 s after the app leaves, whatever else keeps the app running.
    private func wrapUpTimeRunsOut(_ scheduler: ManualScheduler) {
        scheduler.expireWrapUpTimeWhenGiven(true)
        for time in scheduler.wrapUps { time.expire() }
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    private func continuedPass(_ index: PhotoIndex) -> (ManualContinuedProcessing, Task<IndexSummary, any Error>) {
        let processing = ManualContinuedProcessing.permitting(prefix: PhotoIndex.firstIndexPrefix(bundle: bundle), bundleIdentifier: bundle)
        let pass = Task { try await index.indexContinuingInBackground(title: "Indexing", subtitle: nil, through: processing) }
        return (processing, pass)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aContinuedPassGoesOnWhenTheWrapUpTimeRunsOut() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(bundleIdentifier: bundle, info: [:])
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(scheduler: scheduler, batches: batches))
        let (processing, pass) = continuedPass(index)
        await batches.firstStarted()
        wrapUpTimeRunsOut(scheduler)
        batches.release()
        #expect(try await pass.value.embedded == 40)
        #expect(try #require(processing.tasks.first).completions == [true])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func whenTheContinuedTaskEndsTheIndexIsLetGoAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(bundleIdentifier: bundle, info: [:])
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(scheduler: scheduler, batches: batches))
        let (processing, pass) = continuedPass(index)
        await batches.firstStarted()
        #expect(IndexLock.holder(for: index.writer.database) != nil)
        try #require(processing.tasks.first).expire()
        #expect(IndexLock.holder(for: index.writer.database) == nil)
        await #expect(throws: PhotoIndexError.self) { try await pass.value }
        #expect(!index.writer.isWriting)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeGoesOnWhenTheWrapUpTimeRunsOut() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(maintenanceTask, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let config = try config(scheduler: scheduler, batches: batches)
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(maintenanceTask))
        await batches.firstStarted()
        wrapUpTimeRunsOut(scheduler)
        batches.release()
        #expect(await wake.completed())
        #expect(index.lastBackgroundPass?.outcome == .finished)
        #expect(try committed(config).embedded == 40)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func whenTheWakeEndsTheIndexIsLetGoAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(maintenanceTask, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        let index = PhotoIndex(config: try config(scheduler: scheduler, batches: batches))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(maintenanceTask))
        await batches.firstStarted()
        #expect(IndexLock.holder(for: index.writer.database) != nil)
        wake.expire()
        #expect(IndexLock.holder(for: index.writer.database) == nil)
        #expect(await wake.completed() == false)
        #expect(!index.writer.isWriting)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCallerOnAWakeThatLeavesLeavesACallerOnWrapUpTimeItsOwnPass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting("test.wake", bundleIdentifier: bundle)
        try scheduler.register("test.wake") { _ in }
        let wake = try #require(scheduler.wake("test.wake"))
        let batches = SlowBackend.Batches(held: true)
        let config = try config(scheduler: scheduler, batches: batches)
        let index = PhotoIndex(config: config)
        // While the index is busy, the wake's caller and then the app opening each ask for a pass.
        let (gate, opens) = AsyncStream<Void>.makeStream()
        let busy = Task { try await index.writer.exclusively(open: index.opener(.writing)) { _ in for await _ in gate {} } }
        while !index.writer.isWriting { await Task.yield() }
        final class Owner: Sendable {}
        let owner = Owner()
        let woken = Task { try await index.index(options: config.indexOptions, owner: owner, time: .wake(wake), origin: .backgroundWake) }
        try await Task.sleep(for: .milliseconds(50))
        let opened = Task { try await index.index(options: config.indexOptions, owner: owner, origin: .poolKit) }
        try await Task.sleep(for: .milliseconds(50))
        opens.finish()
        try await busy.value
        await batches.firstStarted()
        woken.cancel()
        await #expect(throws: PhotoIndexError.self) { try await woken.value }
        batches.release()
        // A pass on the wake's time is not one the app opening may share: it gets its own, on wrap-up time.
        #expect(try await opened.value.embedded == 40)
        #expect(batches.loads == 2)
        #expect(!scheduler.wrapUps.isEmpty && scheduler.wrapUps.allSatisfy { $0.completions == [true] })
        #expect(!index.writer.isWriting)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func wrapUpTimeThatEndsWhileAResumeReadsTextStopsItBeforeTheFaces() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(bundleIdentifier: bundle, info: [:])
        var config = try config(scheduler: scheduler, batches: SlowBackend.Batches())
        try await PhotoIndex(config: config).index()
        let reads = SlowBackend.Batches(held: true)
        config.textReader = HeldReader(reads: reads)
        let faceLoads = Mutex(0)
        config.faces = FaceSetup(source: "made-up", makeReader: { () throws(FaceModelError) -> any FaceReading in
            faceLoads.withLock { $0 += 1 }
            throw .unreadable("not loaded in this test")
        }) { _ in PoolFaceGrouper(options: FaceGrouping.Options(link: 0.85, minimumNeighbours: 3, accept: 0.6, merge: 0.85)) }
        config.resumesUnfinishedWork = true
        let sleep = ManualSleep()
        config.resumeWait = sleep.wait
        let intents = WorkIntents(directory: directory)
        intents.begin(UnfinishedWork(kind: .text, scope: PhotoQuery(), started: .now))
        intents.begin(UnfinishedWork(kind: .faces, scope: PhotoQuery(), started: .now))
        scheduler.activate()
        // Opening it resumes both, text first.
        let index = PhotoIndex(config: config)
        await reads.firstStarted()
        // Only the time of the text reading runs out; any asked for later would be fresh.
        for time in scheduler.wrapUps { time.expire() }
        // The try ends with the faces left, so the open app waits before the next.
        await sleep.asked()
        #expect(faceLoads.withLock { $0 } == 0)
        #expect(index.unfinished.contains { $0.kind == .faces })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func timeThatEndsWhileTheIndexOpensLetsGoOfTheLockAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(bundleIdentifier: bundle, info: [:])
        let index = PhotoIndex(config: try config(scheduler: scheduler, batches: SlowBackend.Batches()))
        let opening = DispatchSemaphore(value: 0), opened = DispatchSemaphore(value: 0)
        let open = index.opener(.writing)
        // A migration may be writing while the index opens.
        let removal = Task {
            try await index.writer.exclusively(open: { () throws(IndexError) -> OpenedIndex in
                opening.signal()
                opened.wait()
                return try open()
            }) { _ in }
        }
        await withCheckedContinuation { started in DispatchQueue.global().async { opening.wait(); started.resume() } }
        #expect(IndexLock.holder(for: index.writer.database) != nil)
        wrapUpTimeRunsOut(scheduler)
        // A suspended app that holds a lock is ended, so the lock goes before the open returns.
        #expect(IndexLock.holder(for: index.writer.database) == nil)
        opened.signal()
        await #expect(throws: PhotoIndexError.self) { try await removal.value }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWriteCancelledWhileItsWrapUpTimeIsGivenTakesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(bundleIdentifier: bundle, info: [:])
        let index = PhotoIndex(config: try config(scheduler: scheduler, batches: SlowBackend.Batches()))
        let (asking, asked) = AsyncStream<Void>.makeStream()
        let (gate, given) = AsyncStream<Void>.makeStream()
        scheduler.giveWrapUpTime { asked.yield(); for await _ in gate {} }
        let opened = Mutex(false)
        let open = index.opener(.writing)
        let removal = Task {
            try await index.writer.exclusively(open: { () throws(IndexError) -> OpenedIndex in
                opened.withLock { $0 = true }
                return try open()
            }) { _ in }
        }
        for await _ in asking { break }
        removal.cancel()
        given.finish()
        await #expect(throws: PhotoIndexError.self) { try await removal.value }
        #expect(!opened.withLock { $0 })
        #expect(IndexLock.holder(for: index.writer.database) == nil)
        #expect(try #require(scheduler.wrapUps.first).completions == [true])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func twoWakesOfOneRegistrationNeverShareAPass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting("test.wake", bundleIdentifier: bundle)
        try scheduler.register("test.wake") { _ in }
        let first = try #require(scheduler.wake("test.wake")), second = try #require(scheduler.wake("test.wake"))
        let config = try config(scheduler: scheduler, batches: SlowBackend.Batches())
        let index = PhotoIndex(config: config)
        let (gate, opens) = AsyncStream<Void>.makeStream()
        let busy = Task { try await index.writer.exclusively(open: index.opener(.writing)) { _ in for await _ in gate {} } }
        while !index.writer.isWriting { await Task.yield() }
        final class Owner: Sendable {}
        let owner = Owner()
        let early = Task { try await index.index(options: config.indexOptions, owner: owner, time: .wake(first), origin: .backgroundWake) }
        try await Task.sleep(for: .milliseconds(50))
        let late = Task { try await index.index(options: config.indexOptions, owner: owner, time: .wake(second), origin: .backgroundWake) }
        try await Task.sleep(for: .milliseconds(50))
        opens.finish()
        try await busy.value
        // Each grant may end on its own, so each caller runs on its own: the later pass finds everything indexed.
        #expect(try await early.value.embedded == 40)
        #expect(try await late.value.embedded == 0)
    }
}
