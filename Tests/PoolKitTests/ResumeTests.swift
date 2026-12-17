import CoreGraphics
import Foundation
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolSchedulingTesting
@_spi(PoolCLI) import PoolIndexTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// A backend that stops its pass once `stopAfter` batches have committed, as a kill would between two commits.
struct CuttingBackend: EmbeddingBackend {
    final class Cut: Sendable {
        let stopAfter: Int
        private let state = Mutex<(started: Int, images: Int, task: Task<Void, Never>?)>((0, 0, nil))

        init(stopAfter: Int) { self.stopAfter = stopAfter }

        var images: Int { state.withLock { $0.images } }
        var batches: Int { state.withLock { $0.started } }

        /// Counts a batch; the one after `stopAfter` cancels the pass before it is saved.
        func start(_ count: Int) -> Bool {
            state.withLock { state in
                state.started += 1
                state.images += count
                return state.started > stopAfter
            }
        }
    }

    let cut: Cut
    let stop: @Sendable () -> Void

    var imageSide: CGFloat { 16 }
    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { Encoder(cut: cut, stop: stop) }
    func embed(text: String) async throws(ModelError) -> [Float] { [1, 0, 0] }

    struct Encoder: ImageEncoding {
        let cut: Cut
        let stop: @Sendable () -> Void
        var batchSize: Int { 8 }

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            if cut.start(images.count) {
                stop()
                await Task.yield()
            }
            return images.map { _ in [1, 0, 0] }
        }
    }
}

/// Changes to the device's power or heat, posted by the test to whoever watches then.
final class ManualDeviceChanges: Sendable {
    private let watchers = Mutex<(open: [Int: AsyncStream<Void>.Continuation], next: Int)>(([:], 0))

    var watching: Int { watchers.withLock { $0.open.count } }

    @Sendable func watch() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let id = watchers.withLock { watchers in
            defer { watchers.next += 1 }
            watchers.open[watchers.next] = continuation
            return watchers.next
        }
        continuation.onTermination = { [weak self] _ in self?.watchers.withLock { _ = $0.open.removeValue(forKey: id) } }
        return stream
    }

    func post() {
        watchers.withLock { Array($0.open.values) }.forEach { $0.yield() }
    }
}

/// A clock for the waits between tries: each wait is recorded and ends only when the test lets it, or when cancelled.
final class ManualSleep: Sendable {
    private struct Waiter {
        let id: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let state = Mutex<(asked: [Duration], waiting: [Waiter], cancelled: Set<Int>, next: Int)>(([], [], [], 0))
    private let watchers = Mutex<[CheckedContinuation<Void, Never>]>([])

    var asked: [Duration] { state.withLock { $0.asked } }

    @Sendable func wait(_ duration: Duration) async throws {
        let id = state.withLock { state in
            defer { state.next += 1 }
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = state.withLock { state in
                    state.asked.append(duration)
                    if state.cancelled.contains(id) { return true }
                    state.waiting.append(Waiter(id: id, continuation: continuation))
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
                watchers.withLock { watchers in
                    defer { watchers.removeAll() }
                    return watchers
                }.forEach { $0.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.cancelled.insert(id)
                return state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Ends the wait that is running.
    func elapse() {
        let waiter = state.withLock { $0.waiting.isEmpty ? nil : $0.waiting.removeFirst() }
        waiter?.continuation.resume()
    }

    var isWaiting: Bool { state.withLock { !$0.waiting.isEmpty } }

    /// Returns once a wait has been asked for.
    func asked() async {
        await withCheckedContinuation { continuation in
            let asked = watchers.withLock { watchers in
                guard state.withLock({ $0.asked.isEmpty }) else { return true }
                watchers.append(continuation)
                return false
            }
            if asked { continuation.resume() }
        }
    }
}

/// A model each load of which follows the next step of a script: fail at once, save some batches and then fail, or work.
struct ScriptedBackend: EmbeddingBackend {
    enum Step: Sendable { case fail, saveThenFail(batches: Int), work }

    final class Script: Sendable {
        private let steps: Mutex<[Step]>
        init(_ steps: [Step]) { self.steps = Mutex(steps) }
        func next() -> Step { steps.withLock { $0.isEmpty ? .work : $0.removeFirst() } }
    }

    let script: Script

    var imageSide: CGFloat { 16 }
    func embed(text: String) async throws(ModelError) -> [Float] { [1, 0, 0] }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        switch script.next() {
        case .fail: throw .loadFailed("scripted")
        case .saveThenFail(let batches): return Encoder(failAfter: batches)
        case .work: return Encoder(failAfter: nil)
        }
    }

    final class Encoder: ImageEncoding {
        let failAfter: Int?
        private let done = Mutex(0)
        init(failAfter: Int?) { self.failAfter = failAfter }
        var batchSize: Int { 8 }

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            let count = done.withLock { done in
                defer { done += 1 }
                return done
            }
            if let failAfter, count >= failAfter { throw .loadFailed("scripted") }
            return images.map { _ in [1, 0, 0] }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ResumeTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-resume-\(UUID().uuidString)")
    let bundle = "com.example.photos\(UUID().uuidString.prefix(8))"
    var task: String { bundle + ".pool.maintenance" }
    static let photos = 40
    static let batch = 8

    /// A pass cut after `commits` batches committed, then the index reopened.
    @available(macOS 26, iOS 26, visionOS 26, *)
    func cutPass(after commits: Int) async throws -> (config: PoolConfig, cut: CuttingBackend.Cut) {
        let cut = CuttingBackend.Cut(stopAfter: commits)
        let pass = Mutex<Task<IndexSummary, any Error>?>(nil)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.makeEmbedding = { _ in CuttingBackend(cut: cut, stop: { pass.withLock { $0 }?.cancel() }) }
        let index = PhotoIndex(config: config)
        let task = Task { try await index.index() }
        pass.withLock { $0 = task }
        _ = try? await task.value
        return (config, cut)
    }

    @Test(arguments: 0...(photos / batch)) @available(macOS 26, iOS 26, visionOS 26, *)
    func aPassCutAtAnyCommitLosesNothingAndRedoesAtMostOneBatchPerEncoder(commits: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (cut, cutCount) = try await cutPass(after: commits)
        let saved = try committed(cut).embedded
        #expect(saved >= min(commits * Self.batch, Self.photos))
        let reopened = PhotoIndex(config: try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init())))
        if saved < Self.photos { #expect(reopened.unfinished.map(\.kind) == [.index]) }
        let finished = try await reopened.index()
        #expect(try committed(cut).embedded == Self.photos)
        #expect(reopened.unfinished.isEmpty)
        // Images embedded in both runs beyond the library: at most the batch in flight when it was cut, one encoder here.
        let redone = cutCount.images + finished.embedded - Self.photos
        #expect(redone <= Self.batch * cut.indexOptions.encoders)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withKeepCurrentOnReopeningTheAppGoesOnByItself() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await cutPass(after: 2)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        #expect(index.unfinished.map(\.kind) == [.index])
        scheduler.activate()
        try await index.maintenance().reconciled()
        #expect(try committed(config).embedded == Self.photos)
        #expect(index.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withKeepCurrentOnACutPassAlsoGoesOnWithThePhotosOnlyInICloud() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await cutPass(after: 1)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        let base = try #require(config.photoLibrary as? SlowListing).base
        config.photoLibrary = DeviceAndCloudSource(base: base, onDevice: Set(base.records.prefix(Self.photos / 2).map(\.id)))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        scheduler.activate()
        try await index.maintenance().reconciled()
        await Resumption.task(for: index)?.value
        #expect(try committed(config).embedded == Self.photos)
        #expect(index.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCutWakeLeavesNoEntryThatALaunchWouldTakeToICloud() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let batches = SlowBackend.Batches(held: true)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: batches))
        config.scheduler = scheduler
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        await batches.firstStarted()
        wake.expire()
        #expect(await wake.completed() == false)
        #expect(index.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withKeepCurrentOnCutTextWaitsForTheActivationPassThatSyncsFirst() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        config.textReader = FixedTextReader(text: "")
        let index = PhotoIndex(config: config)
        try await index.index()
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .text, started: .now))
        // A launch whose app is active before the activation pass hears of it: resuming alone would read first.
        let launch = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        launch.activate()
        var relaunched = config
        relaunched.scheduler = launch
        let reopened = PhotoIndex(config: relaunched)
        await Resumption.task(for: reopened)?.value
        #expect(reopened.unfinished.map(\.kind) == [.text])
        scheduler.activate()
        try await index.maintenance().reconciled()
        #expect(reopened.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aBackgroundWakeGoesOnWithACutPassByItself() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await cutPass(after: 1)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        #expect(await wake.completed())
        #expect(try committed(config).embedded == Self.photos)
        #expect(index.unfinished.isEmpty)
    }

    /// The app's own pass, stopped after its first batch, in an index that resumes with `sleep`'s waits.
    @available(macOS 26, iOS 26, visionOS 26, *)
    func stoppedPass(active: Bool, sleep: ManualSleep) async throws -> (index: PhotoIndex, config: PoolConfig, scheduler: ManualScheduler) {
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        if active { scheduler.activate() }
        let cut = CuttingBackend.Cut(stopAfter: 1)
        let pass = Mutex<Task<IndexSummary, any Error>?>(nil)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        config.resumeWait = sleep.wait
        config.makeEmbedding = { _ in CuttingBackend(cut: cut, stop: { pass.withLock { $0 }?.cancel() }) }
        let index = PhotoIndex(config: config)
        let first = Task { try await index.index() }
        pass.withLock { $0 = first }
        _ = try? await first.value
        #expect(index.unfinished.map(\.kind) == [.index])
        return (index, config, scheduler)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassStoppedWhileTheAppIsOpenIsTriedAgainAfterTheWait() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleep = ManualSleep()
        let (index, config, _) = try await stoppedPass(active: true, sleep: sleep)
        try await eventually { sleep.isWaiting }
        #expect(try committed(config).embedded < Self.photos)
        let wait = try #require(sleep.asked.first)
        #expect(wait >= .seconds(1) && wait <= .seconds(1.113))
        sleep.elapse()
        try await eventually { index.unfinished.isEmpty }
        #expect(try committed(config).embedded == Self.photos)
        #expect(sleep.asked.count == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassStoppedWhileTheAppIsAwayWaitsForTheAppNotTheClock() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleep = ManualSleep()
        let (index, config, scheduler) = try await stoppedPass(active: false, sleep: sleep)
        try await Task.sleep(for: .milliseconds(100))
        #expect(sleep.asked.isEmpty)
        #expect(try committed(config).embedded < Self.photos)
        scheduler.activate()
        try await eventually { index.unfinished.isEmpty }
        #expect(sleep.asked.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWaitThatEndsAfterThePersonLeftTheAppWaitsForTheirReturn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleep = ManualSleep()
        let (index, config, scheduler) = try await stoppedPass(active: true, sleep: sleep)
        try await eventually { sleep.isWaiting }
        scheduler.deactivate()
        sleep.elapse()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try committed(config).embedded < Self.photos)
        // Coming back tries at once, without another wait.
        scheduler.activate()
        try await eventually { index.unfinished.isEmpty }
        #expect(sleep.asked.count == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anActivationDuringTheWaitTriesAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleep = ManualSleep()
        let (index, _, scheduler) = try await stoppedPass(active: true, sleep: sleep)
        try await eventually { sleep.isWaiting }
        scheduler.activate()
        try await eventually { index.unfinished.isEmpty }
        #expect(!sleep.isWaiting)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func triesThatEndWithWorkLeftWaitLongerAndOneThatSavesPhotosStartsOver() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleep = ManualSleep()
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        scheduler.activate()
        // The app's pass and the first retry fail; the second saves a batch, then fails; the third works.
        let script = ScriptedBackend.Script([.fail, .fail, .saveThenFail(batches: 1), .work])
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        config.resumeWait = sleep.wait
        config.makeEmbedding = { _ in ScriptedBackend(script: script) }
        let index = PhotoIndex(config: config)
        _ = try? await index.index()
        for asked in 1 ... 3 {
            try await eventually { sleep.isWaiting && sleep.asked.count == asked }
            sleep.elapse()
        }
        try await eventually { index.unfinished.isEmpty }
        let waits = sleep.asked
        #expect(waits.count == 3)
        // e times longer, give or take the jitter, then back to about a second after the try that saved photos.
        #expect(waits[1] > waits[0] * 2)
        #expect(waits[2] <= .seconds(1.113))
        #expect(try committed(config).embedded == Self.photos)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withoutKeepCurrentTheNextLaunchGoesOnOnceTheAppIsActive() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await cutPass(after: 1)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        // Launched in the background: nothing runs until the person opens the app.
        let index = PhotoIndex(config: config)
        #expect(index.unfinished.map(\.kind) == [.index])
        try await Task.sleep(for: .milliseconds(100))
        #expect(try committed(config).embedded < Self.photos)
        scheduler.activate()
        await Resumption.task(for: index)?.value
        #expect(try committed(config).embedded == Self.photos)
        #expect(index.unfinished.isEmpty)
        #expect(!scheduler.wrapUps.isEmpty && scheduler.wrapUps.allSatisfy { $0.completions == [true] })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anActivationRightAfterTheAppWasFoundInactiveIsNotMissed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await cutPass(after: 1)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        // A cold launch: the app becomes active just after the resumption found it inactive, and never again.
        config.scheduler = ActivatingAfterFirstRead(scheduler)
        config.resumesUnfinishedWork = true
        let index = PhotoIndex(config: config)
        #expect(index.unfinished.map(\.kind) == [.index])
        try await eventually { try committed(config).embedded == Self.photos && index.unfinished.isEmpty }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aResumeThePowerSettingPausedGoesOnAtTheNextActivation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await cutPass(after: 1)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        let device = TestDevice(lowPower: true)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        config.device = { device.conditions }
        config.deviceSampling = .zero
        config.power = .pauseOnLowPower
        let sleep = ManualSleep()
        config.resumeWait = sleep.wait
        let index = PhotoIndex(config: config)
        // Each try's pass gives its wrap-up time back once it has ended.
        let tries = { scheduler.wrapUps.filter { !$0.completions.isEmpty }.count }
        try await eventually { scheduler.activationObservers > 0 }
        scheduler.activate()
        try await eventually { tries() == 1 }
        #expect(index.unfinished.map(\.kind) == [.index])
        let observers = scheduler.activationObservers
        for n in 2 ... 4 {
            scheduler.activate()
            try await eventually { tries() == n }
        }
        // Every paused try waited on the one observer the directory has, and none on the clock.
        #expect(scheduler.activationObservers == observers)
        #expect(sleep.asked.isEmpty)
        device.set { $0.isLowPowerModeEnabled = false }
        scheduler.activate()
        try await eventually { index.unfinished.isEmpty }
        #expect(try committed(config).embedded == Self.photos)
        // With nothing left, the directory stops observing activations.
        try await eventually { scheduler.activationObservers == 0 }
    }

    /// A launch with the app open whose try `device` pauses at once, then watched through `changes`.
    @available(macOS 26, iOS 26, visionOS 26, *)
    func pausedTry(
        device: TestDevice, changes: ManualDeviceChanges, sleep: ManualSleep, power: PowerPolicy = .pauseOnLowPower,
    ) async throws -> (index: PhotoIndex, config: PoolConfig, scheduler: ManualScheduler) {
        _ = try await cutPass(after: 1)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        scheduler.activate()
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        config.device = { device.conditions }
        config.deviceSampling = .zero
        config.power = power
        config.resumeWait = sleep.wait
        config.deviceChanges = changes.watch
        let index = PhotoIndex(config: config)
        try await eventually { changes.watching == 1 }
        #expect(index.unfinished.map(\.kind) == [.index])
        return (index, config, scheduler)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassPausedForHeatGoesOnOnceTheDeviceCoolsWhileTheAppIsOpen() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = TestDevice(thermal: .serious)
        let changes = ManualDeviceChanges()
        let sleep = ManualSleep()
        let (index, config, _) = try await pausedTry(device: device, changes: changes, sleep: sleep)
        device.set { $0.thermalState = .fair }
        changes.post()
        try await eventually { index.unfinished.isEmpty }
        #expect(try committed(config).embedded == Self.photos)
        #expect(sleep.asked.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassPausedUntilChargingGoesOnOnceTheChargerIsPluggedInWhileTheAppIsOpen() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = TestDevice(charging: false)
        let changes = ManualDeviceChanges()
        let sleep = ManualSleep()
        let (index, config, _) = try await pausedTry(device: device, changes: changes, sleep: sleep, power: .onlyWhileCharging)
        device.set { $0.isCharging = true }
        changes.post()
        try await eventually { index.unfinished.isEmpty }
        #expect(try committed(config).embedded == Self.photos)
        #expect(sleep.asked.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func lowPowerModeEndingWhileTheAppIsAwayWaitsForTheirReturn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = TestDevice(lowPower: true)
        let changes = ManualDeviceChanges()
        let (index, config, scheduler) = try await pausedTry(device: device, changes: changes, sleep: ManualSleep())
        scheduler.deactivate()
        device.set { $0.isLowPowerModeEnabled = false }
        changes.post()
        // It stops watching the device and tries nothing until the person is back.
        try await eventually { changes.watching == 0 }
        #expect(index.unfinished.map(\.kind) == [.index])
        scheduler.activate()
        try await eventually { index.unfinished.isEmpty }
        #expect(try committed(config).embedded == Self.photos)
    }

    /// Returns once `condition` holds, or records an issue after 10 s.
    private func eventually(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () throws -> Bool) async throws {
        for _ in 0 ..< 400 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("The condition never held.", sourceLocation: sourceLocation)
    }

    /// Work that waits for a change no wait brings (a name the index lacks, a face model not installed yet) is kept and
    /// tried at each activation, not on the clock while the app stays open; a call that leaves other work still is.
    @Test(arguments: [UnfinishedWork.Kind.text, .faces]) @available(macOS 26, iOS 26, visionOS 26, *)
    func workThatCannotRunIsTriedAtActivationsNotOnTheClock(kind: UnfinishedWork.Kind) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleep = ManualSleep()
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        scheduler.activate()
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        try await PhotoIndex(config: config).index()
        let asked = Mutex(0)
        if kind == .faces {
            config.faces = .openModel("sface", in: directory)
            config.faces?.isInstalled = { asked.withLock { $0 += 1 }; return false }
        }
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        config.resumeWait = sleep.wait
        var scope = PhotoQuery()
        if kind == .text { scope.albums = ["No such album"] }
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: kind, scope: scope, started: .now))
        // A try: the text job's run gives its wrap-up time back once it ends; the face job asks whether the model is there.
        let tries = { kind == .text ? scheduler.wrapUps.filter { !$0.completions.isEmpty }.count : asked.withLock { $0 } }
        let index = PhotoIndex(config: config)
        try await eventually { tries() == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(sleep.asked.isEmpty)
        scheduler.activate()
        try await eventually { tries() == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(sleep.asked.isEmpty)
        #expect(index.unfinished.map(\.kind) == [kind])

        // As a pass the app started would leave its entry, and arm the loop as the call returns.
        let intents = WorkIntents(directory: directory)
        await Task.detached {
            intents.begin(UnfinishedWork(kind: .index, started: .now))
            Resumption.arm(index, afterCall: true)
        }.value
        try await eventually { sleep.isWaiting }
        sleep.elapse()
        try await eventually { index.unfinished.map(\.kind) == [kind] }
    }

    /// A call that leaves work while the loop decides its own work cannot run: the loop waits for it on the clock, not
    /// for an activation that may not come while the app stays open.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func workLeftAsTheLoopFindsItsOwnBlockedIsGoneOnWith() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleep = ManualSleep()
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        scheduler.activate()
        let reads = AskedWhetherActive(scheduler)
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        try await PhotoIndex(config: config).index()
        let asked = Mutex(0)
        config.faces = .openModel("sface", in: directory)
        config.faces?.isInstalled = { asked.withLock { $0 += 1 }; return false }
        config.scheduler = reads
        config.resumesUnfinishedWork = true
        config.resumeWait = sleep.wait
        let intents = WorkIntents(directory: directory)
        intents.begin(UnfinishedWork(kind: .faces, scope: PhotoQuery(), started: .now))
        // Once the faces were found blocked, while the loop asks whether the app is open, a pass leaves its entry and arms.
        let index = PhotoIndex(config: config)
        reads.once(when: { asked.withLock { $0 } >= 1 }) {
            intents.begin(UnfinishedWork(kind: .index, started: .now))
            Resumption.arm(index, afterCall: true)
        }
        try await eventually { reads.fired }
        try await eventually { sleep.isWaiting }
        sleep.elapse()
        try await eventually { index.unfinished.map(\.kind) == [.faces] }
    }

    /// A call that leaves work just as the loop has found none left and is about to end: the loop goes on with it.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func workLeftJustAsTheLoopEndsIsGoneOnWith() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await cutPass(after: 1)
        let sleep = ManualSleep()
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        scheduler.activate()
        let reads = AskedWhetherActive(scheduler)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = reads
        config.resumesUnfinishedWork = true
        config.resumeWait = sleep.wait
        let index = PhotoIndex(config: config)
        let intents = WorkIntents(directory: directory)
        // As a pass the app started would: its entry written, and the loop armed as the call returns.
        reads.once(when: { intents.all.isEmpty }) {
            intents.begin(UnfinishedWork(kind: .index, started: .now))
            Resumption.arm(index, afterCall: true)
        }
        try await eventually { reads.fired }
        try await eventually { sleep.isWaiting }
        sleep.elapse()
        try await eventually { index.unfinished.isEmpty && Resumption.task(for: index) == nil }
        #expect(try committed(config).embedded == Self.photos)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withTheSwitchOffNothingRunsByItselfAndTheIndexSaysWorkIsLeft() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await cutPass(after: 1)
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: Self.photos, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        let index = PhotoIndex(config: config)
        scheduler.activate()
        try await Task.sleep(for: .milliseconds(100))
        #expect(Resumption.task(for: index) == nil)
        #expect(index.unfinished.map(\.kind) == [.index])
        #expect(try committed(config).embedded < Self.photos)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aWakeGoesOnWithCutTextReadingWithoutAskingTheNetwork() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        let asked = Mutex<[Bool]>([])
        config.photoLibrary = NetworkRecordingSource(base: try #require(config.photoLibrary as? SlowListing).base) { network in
            asked.withLock { $0.append(network) }
        }
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        // Every image reads, with no text in it.
        config.textReader = FixedTextReader(text: "")
        let index = PhotoIndex(config: config)
        try await index.index()
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .text, started: .now))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        _ = await wake.completed()
        #expect(!asked.withLock { $0 }.isEmpty)
        #expect(asked.withLock { $0 }.allSatisfy { $0 == false })
        #expect(index.unfinished.isEmpty)
    }

    /// `remoteWorkers = 0` fetches nothing from iCloud, for text either; a photo only there is not the job's to wait for.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anAppThatFetchesNothingFromICloudReadsTextOnlyFromTheDevice() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        let asked = Mutex<[Bool]>([])
        config.photoLibrary = NetworkRecordingSource(base: try #require(config.photoLibrary as? SlowListing).base, onDeviceOnly: { id in
            (Int(id.split(separator: "-").last ?? "") ?? 0) % 2 == 0
        }) { network in
            asked.withLock { $0.append(network) }
        }
        config.indexOptions.remoteWorkers = 0
        config.resumesUnfinishedWork = false
        config.textReader = FixedTextReader(text: "")
        let index = PhotoIndex(config: config)
        try await index.index()
        let summary = try await index.readText()
        #expect(summary.read == 8 && summary.unreadable == 8)
        #expect(!asked.withLock { $0 }.isEmpty)
        #expect(asked.withLock { $0 }.allSatisfy { $0 == false })
        #expect(index.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCutTextJobIsResumedOverTheSamePhotosOnTheNextOpening() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        let index = PhotoIndex(config: config)
        try await index.index()
        var scope = PhotoQuery()
        scope.kinds = [.photo]
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .text, scope: scope, started: .now))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        scheduler.activate()
        try await index.maintenance().reconciled()
        #expect(index.unfinished.isEmpty)
    }

    @Test func aTextJobScopedToAnOutlineKeepsTheOutlineWhenItIsReadBack() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var scope = PhotoQuery()
        scope.placeCandidates = ["Kadıköy": [[Area(shape: .circle(center: Coordinate(latitude: 40.99, longitude: 29.03), radius: 1_000))]]]
        let intents = WorkIntents(directory: directory)
        intents.begin(UnfinishedWork(kind: .text, scope: scope, started: .now))
        #expect(intents.all.first?.scope?.placeCandidates == scope.placeCandidates)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aTextJobSavedByAnOlderVersionIsResumedAfterAnUpdate() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        let index = PhotoIndex(config: config)
        try await index.index()
        var scope = PhotoQuery()
        scope.kinds = [.photo]
        try Self.olderFile(UnfinishedWork(kind: .text, scope: scope, started: .now)).write(to: WorkIntents(directory: directory).file)
        #expect(index.unfinished.map(\.kind) == [.text])
        #expect(index.unfinished.first?.scope?.kinds == [.photo])
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        scheduler.activate()
        try await index.maintenance().reconciled()
        #expect(index.unfinished.isEmpty)
    }

    /// `work` as an older PoolKit wrote it: its scope lacks fields added since and holds one dropped since,
    /// beside an entry of a kind this version does not know.
    static func olderFile(_ work: UnfinishedWork) throws -> Data {
        var entry = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(work)) as? [String: Any])
        var scope = try #require(entry["scope"] as? [String: Any])
        scope["hybrid"] = nil
        scope["allowPartial"] = nil
        scope["creators"] = nil
        scope["retired"] = true
        entry["scope"] = scope
        let unknown: [String: Any] = ["kind": "captions", "started": 0]
        return try JSONSerialization.data(withJSONObject: ["work": [unknown, entry]])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func textAWakeCouldNotReadOnTheDeviceIsLeftForTheNextOpening() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        // Half the photos are only in iCloud: without the network their images cannot be read.
        config.photoLibrary = NetworkRecordingSource(base: try #require(config.photoLibrary as? SlowListing).base, onDeviceOnly: { id in
            (Int(id.split(separator: "-").last ?? "") ?? 0) % 2 == 0
        }) { _ in }
        config.scheduler = scheduler
        config.resumesUnfinishedWork = true
        config.textReader = FixedTextReader(text: "")
        let index = PhotoIndex(config: config)
        try await index.index()
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .text, started: .now))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        _ = await wake.completed()
        #expect(index.unfinished.map(\.kind) == [.text])
        scheduler.activate()
        try await index.maintenance().reconciled()
        #expect(index.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withTheSwitchOffKeepCurrentLeavesUnfinishedTextAlone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: .init()))
        config.scheduler = scheduler
        let index = PhotoIndex(config: config)
        try await index.index()
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .text, started: .now))
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        scheduler.activate()
        try await index.maintenance().reconciled()
        #expect(index.unfinished.map(\.kind) == [.text])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aTornIntentFileReadsAsNothingAndIsReplacedWhole() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let intents = WorkIntents(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"kind":"ind"#.utf8).write(to: directory.appending(path: WorkIntents.prefix + "index-cut.json"))
        #expect(intents.all.isEmpty)
        let work = UnfinishedWork(kind: .index, started: .now)
        intents.begin(work)
        #expect(intents.all.map(\.kind) == [.index])
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: WorkIntents.prefix + "index-cut.json").path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains(".partial-") }
        #expect(leftovers.isEmpty)
        intents.end(work)
        #expect(!FileManager.default.fileExists(atPath: intents.file(for: work).path))
    }
}

/// A source that records whether each job image may come from the network.
struct NetworkRecordingSource: AssetSource {
    let base: InMemoryAssetSource
    /// Which photos have a copy on the device; the rest load only with the network.
    var onDeviceOnly: @Sendable (String) -> Bool = { _ in true }
    let asked: @Sendable (Bool) -> Void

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
        try? await base.image(for: asset, longSide: side)
    }

    func jobImage(for asset: PhotoRecord, side: CGFloat, network: Bool) async -> CGImage? {
        asked(network)
        guard network || onDeviceOnly(asset.id) else { return nil }
        return try? await base.image(for: asset, longSide: side)
    }
}

/// A scheduler whose app becomes active right after the first time it is asked whether it is.
final class ActivatingAfterFirstRead: BackgroundScheduler {
    private let base: ManualScheduler
    private let read = Mutex(false)

    init(_ base: ManualScheduler) { self.base = base }

    var bundleIdentifier: String? { base.bundleIdentifier }
    func register(_ identifier: String, handler: @escaping @Sendable (any BackgroundWake) -> Void) throws(SchedulingError) {
        try base.register(identifier, handler: handler)
    }
    func submit(_ request: MaintenanceRequest) async throws(SchedulingError) { try await base.submit(request) }
    func cancel(_ identifier: String) { base.cancel(identifier) }
    func onActivation(_ handler: @escaping @Sendable () -> Void) -> ActivationObservation { base.onActivation(handler) }
    func wrapUpTime(for name: String) async -> (any BackgroundWake)? { await base.wrapUpTime(for: name) }

    var isAppActive: Bool {
        get async {
            let active = await base.isAppActive
            if !read.withLock({ defer { $0 = true }; return $0 }) { base.activate() }
            return active
        }
    }
}

/// A scheduler that runs `then`, on a task of its own, the first time it is asked whether the app is active while `when` holds.
final class AskedWhetherActive: BackgroundScheduler {
    private let base: ManualScheduler
    private let hook = Mutex<(when: @Sendable () -> Bool, then: @Sendable () -> Void)?>(nil)
    private let ran = Mutex(false)

    var fired: Bool { ran.withLock { $0 } }

    init(_ base: ManualScheduler) { self.base = base }

    func once(when: @escaping @Sendable () -> Bool, then: @escaping @Sendable () -> Void) {
        hook.withLock { $0 = (when, then) }
    }

    var bundleIdentifier: String? { base.bundleIdentifier }
    func register(_ identifier: String, handler: @escaping @Sendable (any BackgroundWake) -> Void) throws(SchedulingError) {
        try base.register(identifier, handler: handler)
    }
    func submit(_ request: MaintenanceRequest) async throws(SchedulingError) { try await base.submit(request) }
    func cancel(_ identifier: String) { base.cancel(identifier) }
    func onActivation(_ handler: @escaping @Sendable () -> Void) -> ActivationObservation { base.onActivation(handler) }
    func wrapUpTime(for name: String) async -> (any BackgroundWake)? { await base.wrapUpTime(for: name) }

    var isAppActive: Bool {
        get async {
            let then = hook.withLock { hook -> (@Sendable () -> Void)? in
                guard let found = hook, found.when() else { return nil }
                hook = nil
                return found.then
            }
            // On a task of its own, as a call the app makes is.
            if let then { await Task.detached { then() }.value }
            if then != nil { ran.withLock { $0 = true } }
            return await base.isAppActive
        }
    }
}
