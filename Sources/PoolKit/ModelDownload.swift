import Foundation
import Observation
@_spi(PoolCLI) import PoolCategoriesHead
import PoolIndex
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolModels
import Synchronization

/// Where installing the model's files into a config's directory stands, as `PhotoIndex.modelDownload`
/// reports it. It describes the last `prepare()` on the directory in this process, whichever `PhotoIndex`
/// ran it. A file's bytes count as they arrive when the config's downloader says them, as the standard
/// one does on iOS and visionOS, and once the file is in place otherwise.
public enum ModelDownload: Sendable, Hashable {
    /// No `prepare()` has finished for the directory in this process, or the last one failed or was
    /// cancelled. The files may be there all the same: call `prepare()` to find out.
    case notStarted
    /// `prepare()` runs, and its installer has not reported bytes yet.
    case checking
    /// Files are arriving: `completedBytes` is at most `totalBytes`. After a relaunch it starts from the
    /// files in place and the bytes the transfers still running already have.
    case downloading(completedBytes: Int64, totalBytes: Int64)
    /// Files are due, and the transfers wait for a network the downloader may use: none, or only an
    /// expensive one the policy leaves out. They carry on by themselves once one is there. Only a
    /// downloader that says so reports it, as the standard one on iOS and visionOS does.
    case waitingForNetwork(completedBytes: Int64, totalBytes: Int64)
    /// `prepare()` finished without its installer reporting bytes to fetch: everything was there, or the
    /// config has no installer.
    case nothingToFetch
    /// `prepare()` finished after fetching `totalBytes`.
    case done(totalBytes: Int64)

    /// From 0 to 1: 0 until bytes arrive, 1 once `prepare()` has finished.
    public var fractionCompleted: Double {
        switch self {
        case .notStarted, .checking: 0
        case .downloading(let completed, let total), .waitingForNetwork(let completed, let total):
            total > 0 ? min(1, max(0, Double(completed) / Double(total))) : 0
        case .nothingToFetch, .done: 1
        }
    }

    /// The bytes fetched so far; 0 while nothing is known.
    public var completedBytes: Int64 {
        switch self {
        case .notStarted, .checking, .nothingToFetch: 0
        case .downloading(let completed, _), .waitingForNetwork(let completed, _): completed
        case .done(let total): total
        }
    }

    /// The bytes to fetch, once the installer has said; nil before that and when there was nothing to fetch.
    public var totalBytes: Int64? {
        switch self {
        case .notStarted, .checking, .nothingToFetch: nil
        case .downloading(_, let total), .waitingForNetwork(_, let total), .done(let total): total
        }
    }

    enum Event: Equatable {
        case started
        case reported(done: Int64, total: Int64)
        case finished
        case failed
        case network(waiting: Bool)
    }

    /// The one transition: an install that runs again keeps a finished state until it reports bytes, and
    /// only a download under way waits for a network.
    func after(_ event: Event) -> ModelDownload {
        switch event {
        case .started:
            return self == .notStarted ? .checking : self
        case .reported(let done, let total):
            guard done >= 0, done <= total, total > 0 else { return self }
            switch self {
            case .downloading(let before, total): return .downloading(completedBytes: max(before, done), totalBytes: total)
            case .waitingForNetwork(let before, total): return .waitingForNetwork(completedBytes: max(before, done), totalBytes: total)
            case .waitingForNetwork: return .waitingForNetwork(completedBytes: done, totalBytes: total)
            default: return .downloading(completedBytes: done, totalBytes: total)
            }
        case .network(let waiting):
            switch self {
            case .downloading(let done, let total) where waiting: return .waitingForNetwork(completedBytes: done, totalBytes: total)
            case .waitingForNetwork(let done, let total) where !waiting: return .downloading(completedBytes: done, totalBytes: total)
            default: return self
            }
        case .finished:
            switch self {
            case .downloading(_, let total), .waitingForNetwork(_, let total): return .done(totalBytes: total)
            case .done: return self
            default: return .nothingToFetch
            }
        case .failed:
            return .notStarted
        }
    }
}

/// The model files of one directory: one `prepare()` at a time, first come first served, and where the
/// last one stands. Only the call that holds the turn changes the state, and its end gives the turn up.
/// An install also holds a lock file in the directory, so no other process installs there meanwhile.
final class ModelInstallation: Sendable, Observable {
    typealias Progress = @Sendable (_ done: Int64, _ total: Int64) -> Void
    typealias Report = @Sendable (ModelDownload) -> Void

    private let changes = MainThreadChanges(\ModelInstallation.download)
    private let state = Mutex(State())
    private let loadChanges = MainThreadChanges(\ModelInstallation.load)
    private let loadState = Mutex(ModelLoads())
    private let compiling = Mutex<(running: Compile?, started: Int)>((nil, 0))

    /// The compile under way and how many calls wait for it.
    private struct Compile {
        let id: Int
        let task: Task<Void, Never>
        var waiting = 1
    }

    private struct State {
        var download = ModelDownload.notStarted
        /// The ticket of the call that installs now.
        var running: Int?
        var waiting: [(ticket: Int, turn: CheckedContinuation<Bool, Never>)] = []
        var tickets = 0
        /// Counts ended installs, after which what is read from the directory is read again.
        var generation = 0
        /// What the running install's downloader last said, applied once its bytes are under way.
        var waitsForNetwork = false
    }

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    private static let all = Mutex<[String: ModelInstallation]>([:])

    /// The one installation of a model folder in the process, which every config that names it shares.
    static func shared(for directory: URL) -> ModelInstallation {
        let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return all.withLock { all in
            if let installation = all[key] { return installation }
            let installation = ModelInstallation(directory: directory)
            all[key] = installation
            return installation
        }
    }

    /// The lock file's name beside what it guards, as `IndexLock` names it.
    static func lockBase(in directory: URL) -> URL { directory.appending(path: "install") }

    /// What readers of the directory compare to know whether to read it again: the installs that ended in
    /// this process, and the photo categories head on disk, which another process may have replaced.
    var generation: InstallStamp {
        InstallStamp(ends: state.withLock { $0.generation }, head: Self.fileIdentity(directory.appending(path: PhotoCategoryHead.fileName)))
    }

    struct InstallStamp: Hashable, Sendable {
        let ends: Int
        let head: UInt64?
    }

    /// The file's identity on its volume: an install moves a new file into place, so a replaced file has another.
    private static func fileIdentity(_ url: URL) -> UInt64? {
        try? url.resourceValues(forKeys: [.fileIdentifierKey]).fileIdentifier
    }

    var download: ModelDownload {
        changes.access(self)
        return state.withLock { $0.download }
    }

    /// The model's load in this process, whichever call or pass made it.
    var load: ModelLoad {
        loadChanges.access(self)
        return loadState.withLock { $0.now }
    }

    func loadDid(_ event: ModelLoad.Event) {
        let changed = loadState.withLock { loads in
            let before = loads.now
            loads.apply(event)
            return loads.now != before
        }
        if changed { loadChanges.changed(self) }
    }

    /// Runs `compile`, the first load of the directory's image model, unless one is under way, and returns when it has
    /// ended: calls that overlap wait for the one compile and read how it ended from `load`, since a second load of
    /// the model beside the first compiles it again. False for a call cancelled meanwhile; the compile is cancelled
    /// with the last call that waits for it.
    func compiled(_ compile: @escaping @Sendable () async -> Void) async -> Bool {
        let (id, task) = compiling.withLock { state in
            if let running = state.running {
                state.running?.waiting += 1
                return (running.id, running.task)
            }
            state.started += 1
            let id = state.started
            let task = Task { [self] in
                await compile()
                compiling.withLock { if $0.running?.id == id { $0.running = nil } }
            }
            state.running = Compile(id: id, task: task)
            return (id, task)
        }
        if await Indexer<PhotoIndexError>.unlessCancelled({ await task.value }) != nil { return true }
        let isLast = compiling.withLock { state in
            guard state.running?.id == id else { return false }
            state.running?.waiting -= 1
            guard state.running?.waiting == 0 else { return false }
            // Let go before it is cancelled, so a call that comes now starts a compile of its own.
            state.running = nil
            return true
        }
        if isLast {
            task.cancel()
            // It ends at once, leaving Core ML to finish on its own: `load` has heard of it when this returns.
            await task.value
        }
        return false
    }

    /// Runs `install` once every earlier call in this process has ended, and hands `report` each state it
    /// reaches, in order and outside every lock; it returns once `report` has had them all. While `install`
    /// runs, `network` says whether its downloads wait for a network. Without `install` it touches nothing in
    /// the directory. A call cancelled while it waits throws and changes nothing. Other processes are kept out
    /// only while files are put in place (`placing(in:_:)`), since a download may run on while the app is
    /// suspended, and a suspended app must hold no file lock.
    func install(
        report: @escaping Report, network: @escaping @Sendable () -> AsyncStream<Bool> = { AsyncStream { $0.finish() } },
        _ install: ((_ progress: @escaping Progress) async throws(PhotoIndexError) -> Void)?,
    ) async throws(PhotoIndexError) {
        let ticket = try await enter()
        let reports = Reports(report)
        change(.started, ticket: ticket, reports)
        var failure: PhotoIndexError?
        let watching = install == nil ? nil : Task { await watch(network, ticket: ticket, reports) }
        do throws(PhotoIndexError) {
            if let install {
                try await install { [self] done, total in change(.reported(done: done, total: total), ticket: ticket, reports) }
            }
            watching?.cancel()
            await watching?.value
            change(.finished, ticket: ticket, reports)
        } catch {
            watching?.cancel()
            await watching?.value
            change(.failed, ticket: ticket, reports)
            failure = error
        }
        await reports.handedOut()
        if let failure { throw failure }
    }

    @concurrent private func watch(_ network: @Sendable () -> AsyncStream<Bool>, ticket: Int, _ reports: Reports) async {
        for await waiting in network() { change(.network(waiting: waiting), ticket: ticket, reports) }
    }

    /// The end of an install gives the turn to the next call in the same lock, so a progress closure the
    /// installer kept past its call is never heard after it.
    private func change(_ event: ModelDownload.Event, ticket: Int, _ reports: Reports) {
        let (changed, next): (Bool, CheckedContinuation<Bool, Never>?) = state.withLock { state in
            guard state.running == ticket else { return (false, nil) }
            switch event {
            case .started, .finished, .failed: state.waitsForNetwork = false
            case .network(let waiting): state.waitsForNetwork = waiting
            case .reported: break
            }
            var after = state.download.after(event)
            // A wait heard before the first bytes counts once they are.
            if state.waitsForNetwork { after = after.after(.network(waiting: true)) }
            let changed = after != state.download
            state.download = after
            // Under the lock: only the running call changes the state, so reports keep its order.
            if changed { reports.add(after) }
            guard event == .finished || event == .failed else { return (changed, nil) }
            state.generation += 1
            return (changed, handOn(&state))
        }
        if changed {
            changes.changed(self)
            reports.handOut()
        }
        next?.resume(returning: true)
    }

    /// One call's reports: handed out in order by whichever thread finds no one handing them out, so a
    /// report made inline is handed out before its change returns.
    private final class Reports: Sendable {
        private let report: Report
        private let state = Mutex((queue: [ModelDownload](), handing: false, waiting: [CheckedContinuation<Void, Never>]()))

        init(_ report: @escaping Report) {
            self.report = report
        }

        func add(_ download: ModelDownload) {
            state.withLock { $0.queue.append(download) }
        }

        func handOut() {
            let hands = state.withLock { state in
                defer { state.handing = true }
                return !state.handing
            }
            guard hands else { return }
            while true {
                let (next, done): (ModelDownload?, [CheckedContinuation<Void, Never>]) = state.withLock { state in
                    guard state.queue.isEmpty else { return (state.queue.removeFirst(), []) }
                    state.handing = false
                    defer { state.waiting = [] }
                    return (nil, state.waiting)
                }
                guard let next else {
                    for waiter in done { waiter.resume() }
                    return
                }
                report(next)
            }
        }

        /// Returns once every report added so far has been handed out.
        func handedOut() async {
            await withCheckedContinuation { continuation in
                let now = state.withLock { state in
                    guard state.handing || !state.queue.isEmpty else { return true }
                    state.waiting.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        }
    }

    /// Gives the turn to the next call waiting, or frees it.
    private func handOn(_ state: inout State) -> CheckedContinuation<Bool, Never>? {
        guard !state.waiting.isEmpty else {
            state.running = nil
            return nil
        }
        let next = state.waiting.removeFirst()
        state.running = next.ticket
        return next.turn
    }

    /// Runs `place` while no other process puts files into the directory, waiting for one that does; the
    /// kernel lets go of a process that exits. A call cancelled while it waits throws `model.cancelled`.
    static func placing<T>(in directory: URL, _ place: () throws(PhotoIndexError) -> T) async throws(PhotoIndexError) -> T {
        let lock = try await lockDirectory(directory)
        return try withExtendedLifetime(lock) { () throws(PhotoIndexError) -> T in try place() }
    }

    private static func lockDirectory(_ directory: URL) async throws(PhotoIndexError) -> IndexLock {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = lockBase(in: directory)
        do throws(IndexError) {
            // One attempt per wake: only the index's lock is ever probed shared, so retrying at once buys nothing.
            let lock = try await IndexLock.acquire(for: base, waiting: true, retries: 0, onWait: { _ in }) { try await Task.sleep(for: $0 / 20) }
            // A cancel that lands between a wait and a free lock: the lock is let go as `lock` is.
            if Task.isCancelled { throw IndexError.cancelled }
            StorageProtection.protectFile(base.path + IndexLock.suffix)
            return lock
        } catch .cancelled {
            throw .model(.cancelled)
        } catch {
            // Before the first unlock a new file cannot be made either: the index's lock says whether that is why.
            let index = directory.appending(path: PhotoStore.fileName).path + IndexLock.suffix
            if [base.path + IndexLock.suffix, index].contains(where: StorageProtection.isProtected) { throw .protectedData }
            throw .model(.unwritable("Cannot lock the model files: \(error)"))
        }
    }

    private func enter() async throws(PhotoIndexError) -> Int {
        let ticket = state.withLock { state in
            state.tickets += 1
            return state.tickets
        }
        let entered = await withTaskCancellationHandler {
            await withCheckedContinuation { (turn: CheckedContinuation<Bool, Never>) in
                let now: Bool? = state.withLock { state in
                    if Task.isCancelled { return false }
                    guard state.running == nil else {
                        state.waiting.append((ticket, turn))
                        return nil
                    }
                    state.running = ticket
                    return true
                }
                if let now { turn.resume(returning: now) }
            }
        } onCancel: {
            let left = state.withLock { state in
                state.waiting.firstIndex { $0.ticket == ticket }.map { state.waiting.remove(at: $0).turn }
            }
            left?.resume(returning: false)
        }
        guard entered else { throw .model(.cancelled) }
        return ticket
    }
}
