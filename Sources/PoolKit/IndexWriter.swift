import Darwin
import Foundation
import Observation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolScheduling
@_spi(PoolCLI) import PoolSearch
import Synchronization

typealias OpenedIndex = any IndexStore<IndexError> & SearchIndex<IndexError>

/// What keeps the app running in the background while a job holds the index: exactly one, named by whoever starts it.
/// Only that one stops the job, and the writer lets go of the index the moment it does.
enum BackgroundTime: Sendable {
    /// Begun in the foreground: the writer asks for time to finish while it holds the index, and stops before the app is suspended.
    case wrapUp
    /// A maintenance wake the system granted; it reads only what is on the device.
    case wake(any BackgroundWake)
    /// The continued task the person started.
    case continued(any ContinuedTask)

    /// The time the system granted to whoever starts the job, who gives it back; nil for wrap-up time, which the writer asks for itself.
    var granted: (any BackgroundWake)? {
        switch self {
        case .wrapUp: nil
        case .wake(let wake): wake
        case .continued(let task): task
        }
    }

    var isWake: Bool {
        if case .wake = self { true } else { false }
    }
}

/// The one writer of the index in a directory, shared by every `PhotoIndex` of this process: passes,
/// jobs, removals and migrations run one at a time, each holding the directory's index lock, so no other
/// process writes either. A pass asked for while one runs joins the next pass of the same caller (one
/// `PhotoIndex`, so one configuration) on the same time instead of queueing: at most one runs and one waits
/// per caller and time, in the order they were asked, and everyone waiting on one shares its result. A job asked without an
/// owner shares with no one and waits its own turn. It owns what the index is doing, `status`.
final class IndexWriter: Sendable, Observable {
    typealias Open = @Sendable () throws(IndexError) -> OpenedIndex
    typealias Publish = @Sendable (IndexStatus) -> Void
    private typealias Outcome = Result<any Sendable, PhotoIndexError>
    private typealias Pass = @Sendable (_ store: OpenedIndex, _ publish: @escaping Publish) async -> Outcome

    let directory: URL
    private let state = Mutex(State())
    private let changes = MainThreadChanges(\IndexWriter.status)
    private let faceChanges = MainThreadChanges(\IndexWriter.faces)
    private let faceState = Mutex(FaceStatus.notStarted)

    /// Where the last face run of the directory in this process stands.
    var faces: FaceStatus {
        faceChanges.access(self)
        return faceState.withLock { $0 }
    }

    /// Set only by the face run that holds the writer, so its steps arrive in order.
    func facesAre(_ status: FaceStatus) {
        let changed = faceState.withLock { faces in
            defer { faces = status }
            return faces != status
        }
        if changed { faceChanges.changed(self) }
    }
    /// Where every writer asks for time to finish when the app leaves the foreground; the last `PhotoIndex` made sets it.
    private let scheduler = Mutex<(any BackgroundScheduler)?>(nil)

    private static let all = Mutex<[String: IndexWriter]>([:])

    /// The writer of the index in `directory`, the same one for every spelling of its path.
    static func shared(for directory: URL) -> IndexWriter {
        let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return all.withLock { all in
            if let writer = all[key] { return writer }
            let writer = IndexWriter(directory: directory)
            all[key] = writer
            return writer
        }
    }

    private init(directory: URL) {
        self.directory = directory
    }

    var database: URL { directory.appending(path: PhotoStore.fileName) }

    /// The name every writer's wrap-up time goes by.
    static let wrapUpName = "pool.write"

    func takeWrapUpTime(from scheduler: (any BackgroundScheduler)?) {
        guard let scheduler else { return }
        self.scheduler.withLock { $0 = scheduler }
    }

    /// The running pass's last status. A pass that ends well keeps its own, one that fails or is
    /// cancelled puts back the one from before it; `.idle` until a pass reports in this process.
    /// Readable from any thread; observers are told on the main thread.
    var status: IndexStatus {
        changes.access(self)
        return state.withLock { $0.status }
    }

    /// A pass or a removal holds the index.
    var isWriting: Bool { state.withLock { $0.running != nil || $0.exclusive } }

    /// Counts the runs and removals that have ended, whichever `PhotoIndex` asked, and what `noteChange()` was told of
    /// meanwhile: what the index holds may have changed.
    var revision: Int { state.withLock { $0.revision } }

    /// Photos left the index inside a run that goes on: nothing read before this may be taken as current until the run ends.
    func noteChange() {
        state.withLock { $0.revision += 1 }
    }

    private struct Waiter {
        let continuation: CheckedContinuation<Outcome, Never>
        let progress: Publish
    }

    /// Who may join a run: callers of one owner asking for one kind of summary on one time.
    private struct Sharing: Equatable {
        let owner: ObjectIdentifier
        let summary: ObjectIdentifier
        /// The grant itself, as each wake of one registration shares its identifier; nil for wrap-up time.
        let time: ObjectIdentifier?
    }

    private struct Run {
        let id: Int
        /// Nil for a run nobody joins.
        let sharing: Sharing?
        /// Fixed when the run is asked for: only its expiry stops the run.
        let time: BackgroundTime
        let open: Open
        let pass: Pass
        var waiters = [Int: Waiter]()
        var task: Task<Void, Never>?
        /// The status when it started, put back when it fails.
        var before = IndexStatus.idle
    }

    private struct State {
        var running: Run?
        /// At most one per owner and kind of summary, first asked first.
        var queue = [Run]()
        var exclusive = false
        var tickets = 0
        var protectedOnce = false
        var status = IndexStatus.idle
        var heard = 0
        var revision = 0
    }

    /// The photos the directory's passes embed first: what the last `index(startingWith:)` named, or what a pass that
    /// was cut left on disk. Nil is the newest first.
    private let start = Mutex<PhotoQuery?>(nil)

    /// Where a pass of the directory starts now. A running pass reads it before each page.
    var startingWith: PhotoQuery? { start.withLock { $0 } }

    /// Makes `query` where the directory's passes start, the running one from its next page.
    func start(with query: PhotoQuery) {
        start.withLock { $0 = query }
    }

    /// Takes up the order a cut pass left on disk, unless a call in this process has named one.
    func goOn(with stored: PhotoQuery) {
        start.withLock { $0 = $0 ?? stored }
    }

    /// A pass that started with `order` has ended well: the next one starts with the newest, unless a call has
    /// named other photos since that pass last asked.
    func endStart(_ order: PhotoQuery?) {
        start.withLock { if $0 == order { $0 = nil } }
    }

    /// How many times a running pass said something new or did work in this process; it only grows.
    var heard: Int { state.withLock { $0.heard } }

    /// Notes work the running pass did without a new status: a photo loaded or given up on, a batch saved.
    func heardWork() {
        state.withLock { if $0.running != nil { $0.heard += 1 } }
    }

    /// Runs a pass, or joins the one of `owner` that starts next; without an owner it runs by itself, in
    /// its turn. Cancelling the caller leaves the pass; the last caller to leave stops it, and returns
    /// only once its writer has let go of the database. `time` is what keeps the app running for this caller.
    func pass<Summary: Sendable>(
        for owner: AnyObject?, time: BackgroundTime = .wrapUp, open: @escaping Open, progress: @escaping Publish,
        _ pass: @escaping @Sendable (_ store: OpenedIndex, _ publish: @escaping Publish) async -> Result<Summary, PhotoIndexError>,
    ) async throws(PhotoIndexError) -> Summary {
        let sharing = owner.map { Sharing(owner: ObjectIdentifier($0), summary: ObjectIdentifier(Summary.self), time: time.granted.map(ObjectIdentifier.init)) }
        let ticket = state.withLock { state in
            state.tickets += 1
            return state.tickets
        }
        let run = Run(id: ticket, sharing: sharing, time: time, open: open) { store, publish in await pass(store, publish).map { $0 } }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                join(ticket, Waiter(continuation: continuation, progress: progress), run: run)
            }
        } onCancel: {
            leave(ticket)
        }
        // A run is joined only by callers asking for its kind of summary (`Sharing`).
        return try outcome.get() as! Summary
    }

    /// Runs `body` with the index open for writing and its lock held, or throws `indexerRunning` at once
    /// while a pass or another removal holds it. For short work that must not wait behind a pass.
    func exclusively<T>(open: Open, _ body: (OpenedIndex) async throws(PhotoIndexError) -> T) async throws(PhotoIndexError) -> T {
        let entered = state.withLock { state in
            guard state.running == nil, !state.exclusive else { return false }
            state.exclusive = true
            return true
        }
        guard entered else { throw .index(.indexerRunning(pid: getpid())) }
        defer { startNext(afterExclusive: true) }
        let held = HeldWrite()
        return try await section(open: open, held: held, time: .wrapUp, onExpiry: { held.expire() }, body)
    }

    /// Cancels the pass that runs and the one that waits, and returns once the database is let go.
    func stop() async {
        let (task, dropped) = state.withLock { state in
            let dropped = state.queue.flatMap(\.waiters.values)
            state.queue = []
            return (state.running?.task, dropped)
        }
        for waiter in dropped { waiter.continuation.resume(returning: .failure(.indexing(.cancelled))) }
        task?.cancel()
        await task?.value
    }

    private func join(_ ticket: Int, _ waiter: Waiter, run: Run) {
        let cancelled: Bool = state.withLock { state in
            // A caller cancelled before it got here never joins: its leave already ran and found nothing.
            guard !Task.isCancelled else { return true }
            var run = run
            if state.running == nil, !state.exclusive, state.queue.isEmpty {
                run.waiters[ticket] = waiter
                run.before = state.status
                begin(run, in: &state)
            } else if let sharing = run.sharing, let queued = state.queue.firstIndex(where: { $0.sharing == sharing }) {
                state.queue[queued].waiters[ticket] = waiter
            } else {
                run.waiters[ticket] = waiter
                state.queue.append(run)
            }
            return false
        }
        if cancelled { waiter.continuation.resume(returning: .failure(.indexing(.cancelled))) }
    }

    private func leave(_ ticket: Int) {
        enum Leaving {
            case left(Waiter)
            case stops(Task<Void, Never>?)
        }
        let leaving: Leaving? = state.withLock { state in
            if let queued = state.queue.firstIndex(where: { $0.waiters[ticket] != nil }) {
                let waiter = state.queue[queued].waiters.removeValue(forKey: ticket)
                if state.queue[queued].waiters.isEmpty { state.queue.remove(at: queued) }
                return waiter.map(Leaving.left)
            }
            guard let running = state.running, running.waiters[ticket] != nil else { return nil }
            // The last one waiting stops the pass and hears its end.
            guard running.waiters.count > 1 else { return .stops(running.task) }
            return state.running?.waiters.removeValue(forKey: ticket).map(Leaving.left)
        }
        switch leaving {
        case .left(let waiter): waiter.continuation.resume(returning: .failure(.indexing(.cancelled)))
        // Outside the lock: cancellation handlers, the host's among them, run at once and may read `status`.
        case .stops(let task): task?.cancel()
        case nil: break
        }
    }

    /// Makes `run` the running one and starts its task.
    private func begin(_ run: Run, in state: inout State) {
        state.running = run
        state.running?.task = start(run)
    }

    private func start(_ run: Run) -> Task<Void, Never> {
        let held = HeldWrite()
        // The expiry of the run's time stops the run and lets go of everything held once it has unwound.
        let expired: @Sendable () -> Void = { [self, id = run.id] in
            held.expire { state.withLock { $0.running?.id == id ? $0.running?.task : nil }?.cancel() }
        }
        return Task.detached { [self] in
            let outcome: Outcome
            do throws(PhotoIndexError) {
                outcome = .success(try await section(open: run.open, held: held, time: run.time, onExpiry: expired) { store throws(PhotoIndexError) in
                    try await run.pass(store) { [self] status in
                        publish(status, from: run.id)
                        for waiter in waiting() { waiter.progress(status) }
                    }.get()
                })
            } catch {
                outcome = .failure(error)
            }
            // The queued pass takes the slot before anyone hears this one end, so a caller asking again at once queues behind it.
            let (waiters, changed) = state.withLock { state in
                let waiters = state.running.map { Array($0.waiters.values) } ?? []
                let last = if case .failure = outcome { state.running?.before ?? .idle } else { state.status }
                let changed = last != state.status
                state.status = last
                state.running = nil
                state.revision += 1
                promote(&state)
                return (waiters, changed)
            }
            if changed { changes.changed(self) }
            for waiter in waiters { waiter.continuation.resume(returning: outcome) }
        }
    }

    /// Stores the running pass's status, then tells observers, so one that reads as it hears reads the new value.
    private func publish(_ status: IndexStatus, from run: Int) {
        let changed = state.withLock { state in
            // The same status again is a timer's, not work: the model's wait repeats itself every second.
            guard state.running?.id == run, state.status != status else { return false }
            state.status = status
            state.heard += 1
            return true
        }
        if changed { changes.changed(self) }
    }

    private func waiting() -> [Waiter] {
        state.withLock { $0.running.map { Array($0.waiters.values) } ?? [] }
    }

    private func startNext(afterExclusive: Bool) {
        state.withLock { state in
            if afterExclusive {
                state.exclusive = false
                state.revision += 1
            }
            promote(&state)
        }
    }

    private func promote(_ state: inout State) {
        guard state.running == nil, !state.exclusive, !state.queue.isEmpty else { return }
        var next = state.queue.removeFirst()
        next.before = state.status
        begin(next, in: &state)
    }

    /// Keeps the app running on `time`, granted or else wrap-up time asked for here, with `onExpiry` on its expiry;
    /// takes the lock, opens the index for writing, runs `body`, and lets go of the database before the lock: a stop
    /// rolls back what is under way, and nothing is written after it. Wrap-up time goes back once all is let go.
    private func section<T>(
        open: Open, held: HeldWrite, time: BackgroundTime, onExpiry: @escaping @Sendable () -> Void,
        _ body: (OpenedIndex) async throws(PhotoIndexError) -> T,
    ) async throws(PhotoIndexError) -> T {
        if Task.isCancelled { throw .indexing(.cancelled) }
        // Asked for before the lock is taken: the system ends an app suspended while it holds one.
        let wrapUp = time.granted == nil ? await scheduler.withLock({ $0 })?.wrapUpTime(for: Self.wrapUpName) : nil
        defer {
            held.end()
            wrapUp?.complete(success: true)
        }
        // Cancelled while the main actor gave the time: nothing is taken.
        if Task.isCancelled { throw .indexing(.cancelled) }
        // UIKit calls it on the main thread and suspends the app once it returns: everything held lets go at once.
        (time.granted ?? wrapUp)?.onExpiry(onExpiry)
        protectOnce()
        let lock: IndexLock
        do throws(IndexError) {
            lock = try Self.lock(database)
        } catch {
            throw StorageProtection.deferral(error, at: database)
        }
        defer { lock.release() }
        guard held.hold(lock) else { throw .indexing(.cancelled) }
        var store: OpenedIndex?, failure: IndexError?
        // An expiry stops the open too: a migration it makes rolls back rather than keep SQLite's lock through a suspension.
        PhotoStore.$opening.withValue(held.opening) {
            do throws(IndexError) { store = try open() } catch { failure = error }
        }
        if let failure { throw held.isExpired ? .indexing(.cancelled) : StorageProtection.deferral(failure, at: database) }
        defer {
            held.letGo()
            store = nil
        }
        guard let opened = store, held.hold(opened) else { throw .indexing(.cancelled) }
        StorageProtection.protectIndexFiles(of: database)
        #if os(iOS) || os(visionOS)
        // Not on a Mac: its index may hold paid descriptions and typed names, and its backup disk is the person's own.
        StorageProtection.excludeFromBackup(ownedBy: directory)
        #endif
        let result = await withTaskCancellationHandler { () async -> Result<T, PhotoIndexError> in
            do throws(PhotoIndexError) { return .success(try await body(opened)) } catch { return .failure(error) }
        } onCancel: {
            opened.stopWriting()
        }
        return try result.get()
    }

    /// The lock file is the first file a write opens: while the device has not been unlocked since it
    /// started, it is what says so.
    private static func lock(_ database: URL) throws(IndexError) -> IndexLock {
        try? FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try IndexLock(for: database)
    }

    private func protectOnce() {
        let first = state.withLock { state in
            defer { state.protectedOnce = true }
            return !state.protectedOnce
        }
        if first { StorageProtection.protect(directory) }
    }
}

/// What a writer's section holds, handed over as it takes it, so an expiry lets go of all of it at once, an
/// expiry that came first lets it take nothing, and one after the section ended does nothing.
final class HeldWrite: Sendable {
    private struct State {
        var expired = false
        var ended = false
        var lock: IndexLock?
        var store: OpenedIndex?
    }

    private let state = Mutex(State())
    /// Stops the index's own store while it opens, before there is a store to stop.
    let opening = PhotoStore.Opening()
    /// Signalled once the section has let go of its store, so a write the stop interrupted has rolled back.
    private let unwound = DispatchSemaphore(value: 0)
    /// How long an expiry waits for that before it lets go of the lock regardless: the app is suspended once it returns.
    static let unwindLimit = DispatchTimeInterval.seconds(1)

    var isExpired: Bool { state.withLock { $0.expired } }

    /// Lets go of what is held; false, doing nothing, after an earlier expiry or once the section ended. Mid-open
    /// too: the open stops and rolls back, since the system ends an app suspended with a database or file lock held.
    /// `stop` ends the section's work; the lock goes once the store does, so no process takes it while SQLite writes.
    @discardableResult func expire(stop: () -> Void = {}) -> Bool {
        let held = state.withLock { state -> (IndexLock?, OpenedIndex?)? in
            guard !state.expired, !state.ended else { return nil }
            state.expired = true
            return (state.lock, state.store)
        }
        guard let (lock, store) = held else { return false }
        opening.stop()
        store?.stopWriting()
        stop()
        if store != nil { _ = unwound.wait(timeout: .now() + Self.unwindLimit) }
        lock?.release()
        return true
    }

    /// Drops the store so it closes, while an expiry can still let go of the lock.
    func letGo() {
        let held = state.withLock { state in
            defer { state.store = nil }
            return state.store != nil
        }
        if held { unwound.signal() }
    }

    /// Keeps nothing, as the grant whose expiry holds this may outlive the section; called once the lock is released.
    func end() {
        state.withLock { state in
            state.ended = true
            state.lock = nil
            state.store = nil
        }
    }

    /// False, with nothing kept, once expired.
    func hold(_ lock: IndexLock) -> Bool {
        state.withLock { state in
            guard !state.expired else { return false }
            state.lock = lock
            return true
        }
    }

    /// False once expired; the store opened meanwhile then writes nothing.
    func hold(_ store: OpenedIndex) -> Bool {
        let kept = state.withLock { state in
            guard !state.expired else { return false }
            state.store = store
            return true
        }
        if !kept { store.stopWriting() }
        return kept
    }
}
