public import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolScheduling
@_spi(PoolCLI) public import PoolSearch
import Synchronization

/// What the last background wake did, kept in the config's directory across launches.
public struct BackgroundPass: Sendable, Hashable, Codable {
    @frozen public enum Outcome: Sendable, Hashable, Codable {
        /// Every photo it could read on the device is in.
        case finished
        /// It stopped before the end, or is still running, or was killed; the next wake resumes there.
        case interrupted
        /// It waits for the next wake: the device was not unlocked since it started, the library could not
        /// say what it shares, another process indexed (these change nothing), or the power setting paused
        /// it (`paused.low_power`, `paused.heat`, `paused.not_charging`, `paused.by_app`). `code` says which.
        case deferred(code: String)
        /// It failed; `code` is the `PhotoIndexError` code.
        case failed(code: String)
    }

    /// When the wake started.
    public var date: Date
    public var outcome: Outcome
    /// The index after the wake, when it could be read; before it, while it runs or after an expiry or a
    /// kill. Photos only in iCloud stay in `remaining`.
    public var progress: IndexProgress?
}

/// Keeps the index current from the background while the host has opted in: the policy that decides
/// what a wake does and when the next one is asked for. One per app: the task id is the app's.
final class Maintenance: Sendable {
    /// Above this many photos left on the device, a wake waits for the charger: the Pool app's own split
    /// between a small update on battery and a backlog on power (`PoolBackgroundTasks.swift`).
    static let backlogNeedingPower = 500
    /// The first wake is asked for this long after the last one, as the Pool app's local index task does.
    static let firstDelay: TimeInterval = 15 * 60
    /// Wakes that find nothing to do double the delay up to this.
    static let longestDelay: TimeInterval = 24 * 60 * 60

    /// A pass on the time that keeps the app running for it: the wake's, or wrap-up time for one begun while the app is open.
    typealias Run = @Sendable (_ options: IndexOptions, _ time: BackgroundTime, _ progress: @escaping IndexWriter.Publish) async
        -> Result<IndexSummary, PhotoIndexError>
    /// Goes on with the other jobs a call left unfinished (text and, outside a wake, face reading), after the pass.
    /// Returns false when the time ran out before the work did.
    typealias Resume = @Sendable (_ time: BackgroundTime) async -> Bool

    let identifier: String
    let writer: IndexWriter
    private let scheduler: any BackgroundScheduler
    private let file: URL
    private let state: Mutex<State>
    private let now: @Sendable () -> Date

    private struct Stored: Codable, Equatable {
        var optedIn = false
        var idleWakes = 0
        var last: BackgroundPass?
        /// Photos the last pass that read only the device left pending: they are not on it. Optional, as older files lack it.
        var offDevice: Int?
    }

    /// The state file as this process knows it.
    private enum Record {
        /// It is there and could not be read yet: before the first unlock, say. Nothing is written over it until it is.
        case unread
        case known(Stored)

        var stored: Stored? {
            guard case .known(let stored) = self else { return nil }
            return stored
        }

        /// No file is a record of defaults, and so is one that cannot be decoded; unread while its bytes cannot be read.
        static func read(_ file: URL) -> Record {
            do {
                let data = try Data(contentsOf: file)
                return .known((try? JSONDecoder().decode(Stored.self, from: data)) ?? Stored())
            } catch CocoaError.fileReadNoSuchFile {
                return .known(Stored())
            } catch {
                return .unread
            }
        }
    }

    private struct State {
        var record: Record
        var registered = false
        var run: Run?
        var resume: Resume?
        var progress: (@Sendable () async -> IndexProgress?)?
        var options = IndexOptions()
        /// The library keeps photos elsewhere too (iCloud): only then is a photo a pass could not load on the device off it.
        var hasRemoteStore = false
        /// The power setting runs only on the charger, so every wake asks for it.
        var requiresCharging = false
        var wake: Task<Void, Never>?
        var activation: Task<Void, Never>?
        /// The request asked for at registration, when the host had opted in at an earlier launch.
        var launchRequest: Task<Void, Never>?
        /// The request this process last made; nil once a wake took it.
        var asked: MaintenanceRequest?
    }

    private static let all = Mutex<[String: Maintenance]>([:])

    /// The app's one, for the first directory asked; a different directory gets that one too, and is refused by the caller.
    static func shared(identifier: String, scheduler: any BackgroundScheduler, writer: IndexWriter, now: @escaping @Sendable () -> Date = Date.init) -> Maintenance {
        all.withLock { all in
            if let maintenance = all[identifier] { return maintenance }
            let maintenance = Maintenance(identifier: identifier, scheduler: scheduler, writer: writer, now: now)
            all[identifier] = maintenance
            return maintenance
        }
    }

    static func identifier(bundle: String) -> String { bundle + ".pool.maintenance" }

    static let fileName = "background.json"

    private init(identifier: String, scheduler: any BackgroundScheduler, writer: IndexWriter, now: @escaping @Sendable () -> Date) {
        self.identifier = identifier
        self.scheduler = scheduler
        self.writer = writer
        self.now = now
        file = writer.directory.appending(path: Self.fileName)
        state = Mutex(State(record: Record.read(file)))
    }

    var optedIn: Bool { known()?.optedIn ?? false }
    var last: BackgroundPass? { known()?.last }

    /// Registers the task once per process and asks for a wake when the host has opted in.
    func register(
        options: IndexOptions, hasRemoteStore: Bool, requiresCharging: Bool = false, run: @escaping Run,
        resume: @escaping Resume = { _ in true }, progress: @escaping @Sendable () async -> IndexProgress?,
    ) throws(SchedulingError) {
        let first = state.withLock { state in
            state.run = run
            state.resume = resume
            state.progress = progress
            state.options = options
            state.hasRemoteStore = hasRemoteStore
            state.requiresCharging = requiresCharging
            defer { state.registered = true }
            return !state.registered
        }
        guard first else { return }
        do throws(SchedulingError) {
            try scheduler.register(identifier) { [self] wake in handle(wake) }
        } catch {
            state.withLock { $0.registered = false }
            throw error
        }
        scheduler.onActivation { [self] in activated() }
        // Checked under the lock an opt-out takes, so it either sees this task or this sees the opt-out.
        state.withLock { state in
            guard state.record.stored?.optedIn == true else { return }
            state.launchRequest = Task { [self] in _ = try? await ask() }
        }
    }

    /// Turns maintenance on or off; off drops the pending request, stops the work it started and
    /// returns once that work has ended, so nothing it started runs after.
    func setKeepsCurrent(_ on: Bool) async throws(PhotoIndexError) {
        try save { $0.optedIn = on; $0.idleWakes = 0 }
        if on {
            do throws(SchedulingError) { try await ask() } catch { throw .scheduling(error) }
        } else {
            scheduler.cancel(identifier)
            let started = state.withLock { state in
                defer { state.asked = nil }
                return [state.wake, state.activation, state.launchRequest].compactMap(\.self)
            }
            for task in started { task.cancel() }
            for task in started { await task.value }
        }
    }

    /// One wake at a time: a second one while the first runs gives its time back at once.
    func handle(_ wake: any BackgroundWake) {
        let task: Task<Void, Never>? = state.withLock { state in
            state.asked = nil
            guard state.wake == nil, let run = state.run else { return nil }
            let options = Self.localOnly(state.options)
            let task = Task { [self] in await work(wake, run: run, options: options) }
            state.wake = task
            return task
        }
        guard let task else { return wake.complete(success: true) }
        // Stops this wake's own work, never a pass the host asked for; the writer lets go of the index on it too.
        wake.onExpiry { task.cancel() }
    }

    /// Photos only in iCloud stay pending: a wake never downloads.
    static func localOnly(_ options: IndexOptions) -> IndexOptions {
        var options = options
        options.remoteWorkers = 0
        return options
    }

    private func work(_ wake: any BackgroundWake, run: Run, options: IndexOptions) async {
        let success = await attempt(wake, run: run, options: options)
        // Freed before the system hears the end, so the successor it may start at once is not refused as a second wake.
        state.withLock { $0.wake = nil }
        wake.complete(success: success)
    }

    /// What a wake does, and whether it got everything in.
    private func attempt(_ wake: any BackgroundWake, run: Run, options: IndexOptions) async -> Bool {
        guard known() != nil else {
            // The choice cannot be read now: nothing changes, and another wake is asked for to read it then.
            _ = try? await scheduler.submit(MaintenanceRequest(
                identifier: identifier, earliestBegin: now().addingTimeInterval(Self.firstDelay), requiresExternalPower: false))
            return false
        }
        guard optedIn else {
            scheduler.cancel(identifier)
            return true
        }
        // A successor first: whatever happens to this wake, another is asked for.
        _ = try? await ask()
        let idleWakes = known()?.idleWakes ?? 0
        // Recorded as cut short and idle before the work, so a kill leaves the record and backs off.
        let started = now()
        let before = await state.withLock({ $0.progress })?()
        guard !Task.isCancelled else { return false }
        try? save { stored in
            stored.last = BackgroundPass(date: started, outcome: .interrupted, progress: before)
            stored.idleWakes = idleWakes + 1
        }
        guard !Task.isCancelled else { return false }
        IndexingSignposts.started("Background wake")
        // What the pass reports while it runs: an expiry ends it before any summary.
        let reported = Mutex(PassProgress())
        let result = await IndexingSignposts.interval("Background wake") {
            await run(options, .wake(wake)) { status in reported.withLock { $0.note(status) } }
        }
        IndexingSignposts.ended("Background wake", result)
        guard !Task.isCancelled else {
            // The system ended it after it finished photos, so it was not idle: the next asks for the delay this one did.
            if reported.withLock({ $0.finished }) { try? save { $0.idleWakes = idleWakes } }
            return false
        }
        if case .success(let summary) = result, summary.paused == nil { _ = await state.withLock({ $0.resume })?(.wake(wake)) }
        let outcome = Self.outcome(result, cancelled: Task.isCancelled)
        let progress = await state.withLock({ $0.progress })?()
        let offDevice = offDevice(result, limit: options.limit)
        try? save { stored in
            stored.last = BackgroundPass(date: started, outcome: outcome, progress: progress)
            stored.offDevice = offDevice ?? stored.offDevice
            switch outcome {
            case .finished, .interrupted: stored.idleWakes = Self.yielded(result) ? 0 : idleWakes + 1
            case .failed: stored.idleWakes = idleWakes + 1
            case .deferred: stored.idleWakes = idleWakes
            }
        }
        if !Task.isCancelled { _ = try? await ask() }
        return outcome == .finished
    }

    private func activated() {
        guard known() != nil else { return }
        state.withLock { current in
            guard current.record.stored?.optedIn == true, current.activation == nil, let run = current.run else { return }
            let options = Self.localOnly(current.options)
            current.activation = Task { [self] in
                defer { state.withLock { $0.activation = nil } }
                // Begun as the app opens: the writer asks for the time to finish should the person leave, and stops before a suspension.
                let result = await IndexingSignposts.interval("Activation pass") { await run(options, .wrapUp) { _ in } }
                IndexingSignposts.ended("Activation pass", result)
                if let offDevice = offDevice(result, limit: options.limit) { try? save { $0.offDevice = offDevice } }
                guard !Task.isCancelled, !result.stopped else { return }
                if case .success(let summary) = result, summary.paused == nil, await state.withLock({ $0.resume })?(.wrapUp) == false { return }
                guard !Task.isCancelled else { return }
                // A request still waiting keeps its place, as asking again would push it later on every open;
                // a backlog that crossed the charger threshold since changes only its charger requirement.
                let needsPower = await needsCharger()
                if let asked = state.withLock({ $0.asked }), asked.earliestBegin > now() {
                    guard asked.requiresExternalPower != needsPower else { return }
                    _ = try? await ask(earliestBegin: asked.earliestBegin)
                } else {
                    _ = try? await ask()
                }
            }
        }
    }

    /// The charger rule: the power setting asks for it, or the backlog on the device is large.
    private func needsCharger() async -> Bool {
        let required = state.withLock { $0.requiresCharging }
        return required ? true : await backlogOnDevice() > Self.backlogNeedingPower
    }

    /// The photos left that a wake can read: those only in iCloud, which it never fetches, do not count.
    private func backlogOnDevice() async -> Int {
        let remaining = await state.withLock({ $0.progress })?()?.remaining ?? 0
        return max(0, remaining - (known()?.offDevice ?? 0))
    }

    /// The photos a device-only pass left pending, less timed-out loads; nil keeps the stored count after a
    /// failed or paused pass. A pass `limit` stopped short of some pending photos saw only part of those in
    /// iCloud: it keeps the stored count, less the photos it took off the pending list, which may have been
    /// among them, or the ones it saw, whichever is more. Without a remote store none is off the device.
    private func offDevice(_ result: Result<IndexSummary, PhotoIndexError>, limit: Int?) -> Int? {
        guard case .success(let summary) = result, summary.paused == nil else { return nil }
        guard state.withLock({ $0.hasRemoteStore }) else { return 0 }
        let missed = min(summary.unavailable - summary.timedOut, summary.progress.remaining)
        let stoppedShort = limit.map { summary.embedded + summary.failed + summary.unavailable >= $0 } ?? false
        guard stoppedShort, summary.progress.remaining > summary.unavailable else { return missed }
        let carried = (known()?.offDevice ?? 0) - summary.embedded - summary.failed
        return max(missed, carried)
    }

    /// Asks for the next wake: later after wakes that found nothing, on the charger for a backlog. A
    /// request that lands after the host opted out is taken back.
    @discardableResult
    func ask(earliestBegin: Date? = nil) async throws(SchedulingError) -> MaintenanceRequest {
        let needsPower = await needsCharger()
        let idle = known()?.idleWakes ?? 0
        let request = MaintenanceRequest(
            identifier: identifier, earliestBegin: earliestBegin ?? now().addingTimeInterval(Self.delay(afterIdleWakes: idle)),
            requiresExternalPower: needsPower)
        try await scheduler.submit(request)
        let stillOn = state.withLock { state in
            let on = state.record.stored?.optedIn == true
            if on { state.asked = request }
            return on
        }
        if !stillOn { scheduler.cancel(identifier) }
        return request
    }

    static func delay(afterIdleWakes idle: Int) -> TimeInterval {
        min(longestDelay, firstDelay * pow(2, Double(min(idle, 16))))
    }

    /// The counts one pass reports, from its first after the library sync to its last.
    struct PassProgress {
        private var first: IndexProgress?
        private var last: IndexProgress?

        mutating func note(_ status: IndexStatus) {
            let progress: IndexProgress
            switch status {
            case .embedding(let reported, _), .ready(let reported), .paused(_, let reported): progress = reported
            case .idle, .readingLibrary, .listingLibrary, .savingLibrary, .loadingModel, .readingCreators, .readingText, .describing,
                .readingFaces:
                return
            }
            if first == nil { first = progress }
            last = progress
        }

        /// Whether the pass embedded or failed photos; the sync's removals are already in its first counts.
        var finished: Bool {
            guard let first, let last else { return false }
            return last.embedded + last.failed > first.embedded + first.failed
        }
    }

    static func yielded(_ result: Result<IndexSummary, PhotoIndexError>) -> Bool {
        guard case .success(let summary) = result else { return false }
        return summary.embedded > 0 || summary.sync.values.contains { $0.inserted + $0.updated + $0.deleted > 0 }
    }

    static func outcome(_ result: Result<IndexSummary, PhotoIndexError>, cancelled: Bool) -> BackgroundPass.Outcome {
        switch result {
        case .success(let summary):
            if let pause = summary.paused { .deferred(code: "paused.\(pause.code)") }
            else { summary.progress.remaining > 0 && cancelled ? .interrupted : .finished }
        case .failure(let error):
            switch error {
            case _ where error.stopped: .interrupted
            case .protectedData, .index(.indexerRunning), .indexing(.index(.indexerRunning)), .source, .indexing(.source): .deferred(code: error.code)
            default: cancelled ? .interrupted : .failed(code: error.code)
            }
        }
    }

    /// Changes the state and writes the file in one step under the lock, so two saves never undo each
    /// other; what this process holds changes only once the file is written. A file that still cannot be read
    /// is never written over: that throws `.protectedData`.
    private func save(_ change: (inout Stored) -> Void) throws(PhotoIndexError) {
        let file = file
        let failure: PhotoIndexError? = state.withLock { state in
            if case .unread = state.record { state.record = Record.read(file) }
            guard var stored = state.record.stored else { return .protectedData }
            change(&stored)
            do throws(PhotoIndexError) {
                guard let data = try? JSONEncoder().encode(stored) else { return .index(.io("Cannot encode \(file.path)")) }
                try DurableFile.write(data, to: file)
            } catch {
                return error
            }
            state.record = .known(stored)
            return nil
        }
        if let failure { throw failure }
    }

    /// What a directory's state file says, read without making a policy for it.
    static func stored(in directory: URL) -> (optedIn: Bool, last: BackgroundPass?) {
        let stored = Record.read(directory.appending(path: fileName)).stored
        return (stored?.optedIn ?? false, stored?.last)
    }

    /// The app's policy when one was made in this process, without making one.
    static func existing(identifier: String) -> Maintenance? { all.withLock { $0[identifier] } }

    /// An activation pass is running.
    var isReconciling: Bool { state.withLock { $0.activation != nil } }

    /// Returns once the activation pass running now, if any, has ended.
    func reconciled() async { await state.withLock({ $0.activation })?.value }

    /// The state file's record, read again while it could not be read before; nil while it still cannot be.
    private func known() -> Stored? {
        state.withLock { state in
            if case .unread = state.record { state.record = Record.read(file) }
            return state.record.stored
        }
    }
}

extension PhotoIndexError {
    /// The work was stopped, by its caller or by the end of its time.
    var stopped: Bool {
        switch self {
        case .indexing(.cancelled), .index(.cancelled): true
        default: false
        }
    }
}

extension Result<IndexSummary, PhotoIndexError> {
    var stopped: Bool {
        guard case .failure(let error) = self else { return false }
        return error.stopped
    }
}
