import CryptoKit
import Foundation
import Network
import PoolDownloads
import Synchronization

/// The download tasks of one session that reports to a delegate. A task carries its key in
/// `taskDescription`, so a session made again under the same identifier finds the tasks an earlier run
/// left, and a file that finished with no one waiting is kept in `staging` under that key until a
/// download asks for it. Nothing stands under a key before the system has handed over the whole file.
final class Transfers: NSObject, URLSessionDownloadDelegate, Sendable {
    typealias Outcome = Result<(file: URL, status: Int?), DownloadError>
    /// Tells `changed` whether the network allows the downloads, at once and at each change, until the returned stop runs.
    typealias NetworkWatch = @Sendable (_ changed: @escaping @Sendable (_ allows: Bool) -> Void) -> @Sendable () -> Void

    /// A class: a bare closure kept in a `Mutex` gains a thunk at every read.
    private final class Stop: Sendable {
        let run: @Sendable () -> Void

        init(_ run: @escaping @Sendable () -> Void) {
            self.run = run
        }
    }

    /// One call waiting on a task. A class: a bare closure kept in a `Mutex` gains a thunk at every read.
    private final class Waiter: Sendable {
        let request: URLRequest
        let received: @Sendable (Int64) -> Void
        let end: CheckedContinuation<Outcome, Never>

        init(request: URLRequest, received: @escaping @Sendable (Int64) -> Void, end: CheckedContinuation<Outcome, Never>) {
            self.request = request
            self.received = received
            self.end = end
        }
    }

    private struct Live {
        let task: URLSessionDownloadTask
        /// Left by an earlier run of the app, not started by a call in this one.
        var isAdopted = false
        var waiters: [UUID: Waiter] = [:]
        /// While the task is cancelled for its resume data: the calls that left it.
        var leaving: [Waiter]?
    }

    /// What `didFinishDownloadingTo` kept of a task, until `didCompleteWithError` says how it ended.
    private enum Arrival {
        case file(URL, status: Int?)
        case lost(String)
    }

    private struct State {
        var session: URLSession?
        var isConnected = false
        var connecting: [CheckedContinuation<Void, Never>] = []
        var live: [String: Live] = [:]
        var arrived: [Int: Arrival] = [:]
        /// The tasks whose end this process has handled.
        var ended: Set<Int> = []
        /// The system finished handing over events while no one waited for it.
        var eventsHandled = false
        var awaitingEvents: [UUID: CheckedContinuation<Void, Never>] = [:]
        /// Those listening to `waitingForNetwork()`; the network is watched only while there are any.
        var listeners: [UUID: AsyncStream<Bool>.Continuation] = [:]
        var isWatching = false
        var stopWatching: Stop?
        var networkAllows = true
        var isWaiting = false
        /// Answers for the listeners, yielded after the lock in the order they were made.
        var notices: [(listener: AsyncStream<Bool>.Continuation, waiting: Bool)] = []
        var isDelivering = false
    }

    private static let arrivingPrefix = "arriving-"
    private static let resumeSuffix = ".resume"
    private static let background = Mutex<[String: Transfers]>([:])

    let identifier: String?
    let staging: URL
    private let network: NetworkWatch?
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration
    private let queue: OperationQueue
    private let state = Mutex(State())

    init(
        identifier: String? = nil, staging: URL, network: NetworkWatch? = nil,
        configuration: @escaping @Sendable () -> URLSessionConfiguration,
    ) {
        self.identifier = identifier
        self.staging = staging
        self.network = network
        makeConfiguration = configuration
        queue = OperationQueue()
        // One event at a time, so a task's file is kept before its end is handled.
        queue.maxConcurrentOperationCount = 1
    }

    /// The process's one set of transfers for the background session `identifier`, shaped by the first `policy` asked for.
    static func background(identifier: String, policy: DownloadPolicy) -> Transfers {
        background.withLock { made in
            if let transfers = made[identifier] { return transfers }
            let staging = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: identifier)
            let transfers = Transfers(identifier: identifier, staging: staging, network: pathWatch(policy)) {
                backgroundConfiguration(identifier: identifier, policy: policy)
            }
            made[identifier] = transfers
            return transfers
        }
    }

    /// Not discretionary, wakes the app, and carries the policy for tasks made from resume data, which have no request.
    static func backgroundConfiguration(identifier: String, policy: DownloadPolicy) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.allowsExpensiveNetworkAccess = policy.allowsExpensiveNetworks
        configuration.allowsCellularAccess = policy.allowsExpensiveNetworks
        return configuration
    }

    static func key(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The interfaces `policy`'s requests may not use. A monitor without them sees the path those requests get:
    /// the device's default path counts cellular that is only a fallback behind Wi-Fi, and is then expensive.
    static func prohibitedInterfaces(under policy: DownloadPolicy) -> [NWInterface.InterfaceType] {
        policy.allowsExpensiveNetworks ? [] : [.cellular]
    }

    /// Whether a download may use a path watched without `prohibitedInterfaces(under:)`. Without cellular, a path
    /// may still be satisfied through a VPN tunnel (type other) that runs over cellular, so it needs Wi-Fi or a wire.
    static func mayStart(
        isReachable: Bool, isExpensive: Bool, interfaces: [NWInterface.InterfaceType], under policy: DownloadPolicy,
    ) -> Bool {
        guard isReachable else { return false }
        if policy.allowsExpensiveNetworks { return true }
        return !isExpensive && interfaces.contains { $0 == .wifi || $0 == .wiredEthernet }
    }

    /// The network path `policy`'s requests may use, judged by `mayStart`.
    static func pathWatch(_ policy: DownloadPolicy) -> NetworkWatch {
        { changed in
            let monitor = NWPathMonitor(prohibitedInterfaceTypes: prohibitedInterfaces(under: policy))
            monitor.pathUpdateHandler = { path in
                changed(mayStart(
                    isReachable: path.status == .satisfied, isExpensive: path.isExpensive,
                    interfaces: path.availableInterfaces.map(\.type), under: policy))
            }
            monitor.start(queue: DispatchQueue(label: "day.pool.downloads.network"))
            return { monitor.cancel() }
        }
    }

    /// Whether a transfer runs and the network leaves it waiting: the answer now, then each change. The
    /// system tells no delegate of a background session that its tasks wait, so the network is watched here.
    func waitingForNetwork() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        guard let network else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        let starts = state.withLock { state in
            state.listeners[id] = continuation
            state.notices.append((continuation, state.isWaiting))
            defer { state.isWatching = true }
            return !state.isWatching
        }
        deliverNotices()
        continuation.onTermination = { [self] _ in
            let stop = state.withLock { state in
                state.listeners[id] = nil
                guard state.listeners.isEmpty else { return nil as Stop? }
                state.isWatching = false
                state.networkAllows = true
                refreshWaiting(&state)
                defer { state.stopWatching = nil }
                return state.stopWatching
            }
            // No delivery here: this runs under the stream's own lock, and the next change delivers what is queued.
            stop?.run()
        }
        guard starts else { return stream }
        // Started outside the lock, since a watch may answer at once; stopped at once if everyone left meanwhile.
        let stop = Stop(network { [self] allows in
            state.withLock { state in
                guard state.isWatching else { return }
                state.networkAllows = allows
                refreshWaiting(&state)
            }
            deliverNotices()
        })
        let left = state.withLock { state in
            guard state.isWatching, state.stopWatching == nil else { return true }
            state.stopWatching = stop
            return false
        }
        if left { stop.run() }
        return stream
    }

    /// Under the lock, so listeners hear each change once and in order; `deliverNotices()` yields it.
    private func refreshWaiting(_ state: inout State) {
        let waiting = !state.networkAllows && state.live.values.contains { !$0.waiters.isEmpty }
        guard waiting != state.isWaiting else { return }
        state.isWaiting = waiting
        state.notices += state.listeners.values.map { ($0, waiting) }
    }

    /// Yields outside the lock: a listener's cancellation holds its task's and its stream's locks while it takes
    /// this one. One caller delivers at a time, so the answers keep their order.
    private func deliverNotices() {
        var claimed = false
        while true {
            let batch: [(listener: AsyncStream<Bool>.Continuation, waiting: Bool)]? = state.withLock { state in
                guard claimed || !state.isDelivering else { return nil }
                guard !state.notices.isEmpty else {
                    state.isDelivering = false
                    return nil
                }
                state.isDelivering = true
                defer { state.notices = [] }
                return state.notices
            }
            guard let batch else { return }
            claimed = true
            for notice in batch { notice.listener.yield(notice.waiting) }
        }
    }

    func staged(_ key: String) -> URL { staging.appending(path: key) }
    func resumeData(_ key: String) -> URL { staging.appending(path: key + Self.resumeSuffix) }

    /// Ends the session and cancels its tasks.
    func invalidate() {
        state.withLock { $0.session }?.invalidateAndCancel()
    }


    func download(
        _ request: URLRequest, policy: DownloadPolicy, received: @escaping @Sendable (Int64) -> Void,
    ) async throws(DownloadError) -> (file: URL, status: Int?) {
        guard let url = request.url else { throw .failed("The request has no URL.") }
        let key = Self.key(for: url), id = UUID()
        await connect()
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { end in
                join(key, id, Waiter(request: policy.shaped(request), received: received, end: end))
            }
        } onCancel: {
            leave(key, id)
        }
        return try outcome.get()
    }

    private enum Join {
        case end(Outcome)
        case wait(URLSessionDownloadTask)
        case start(URLSessionDownloadTask)
    }

    private func join(_ key: String, _ id: UUID, _ waiter: Waiter) {
        let step: Join = state.withLock { state in
            defer { refreshWaiting(&state) }
            // Under the lock `leave` takes: a cancel is seen here or finds the waiter there.
            if Task.isCancelled { return .end(.failure(.cancelled)) }
            if let task = state.live[key]?.task {
                state.live[key]?.waiters[id] = waiter
                return .wait(task)
            }
            if let file = claimStaged(key) { return .end(.success((file, 200))) }
            guard let task = start(key, [id: waiter], in: &state) else { return .end(.failure(.failed("The download session has ended."))) }
            return .start(task)
        }
        deliverNotices()
        switch step {
        case .end(let outcome): waiter.end.resume(returning: outcome)
        case .wait(let task): waiter.received(task.countOfBytesReceived)
        case .start(let task): task.resume()
        }
    }

    /// A new task for `key`, from the resume data an earlier one left when there is any. That data is
    /// used once: when it no longer holds, the attempt fails and the next starts from the beginning.
    private func start(_ key: String, _ waiters: [UUID: Waiter], in state: inout State) -> URLSessionDownloadTask? {
        guard let session = state.session, let request = waiters.values.first?.request else { return nil }
        let task: URLSessionDownloadTask
        if let resume = try? Data(contentsOf: resumeData(key)) {
            try? FileManager.default.removeItem(at: resumeData(key))
            task = session.downloadTask(withResumeData: resume)
        } else {
            task = session.downloadTask(with: request)
        }
        task.taskDescription = key
        state.live[key] = Live(task: task, waiters: waiters)
        return task
    }

    /// The file kept under `key`, renamed so that it is the caller's alone. Called under the lock.
    private func claimStaged(_ key: String) -> URL? {
        let own = arriving()
        return (try? FileManager.default.moveItem(at: staged(key), to: own)) == nil ? nil : own
    }

    private func arriving() -> URL { staging.appending(path: Self.arrivingPrefix + UUID().uuidString) }

    /// A cancelled call leaves its task. The last one to leave stops the task for its resume data and
    /// ends once that is kept, so a download asked for right after starts from it.
    private func leave(_ key: String, _ id: UUID) {
        let (left, stopping): (Waiter?, URLSessionDownloadTask?) = state.withLock { state in
            defer { refreshWaiting(&state) }
            guard let waiter = state.live[key]?.waiters.removeValue(forKey: id) else { return (nil, nil) }
            guard state.live[key]?.waiters.isEmpty == true, state.live[key]?.leaving == nil else { return (waiter, nil) }
            state.live[key]?.leaving = [waiter]
            return (nil, state.live[key]?.task)
        }
        deliverNotices()
        left?.end.resume(returning: .failure(.cancelled))
        stopping?.cancel { [self] resume in stopped(key, stopping, resume: resume) }
    }

    private func stopped(_ key: String, _ task: URLSessionDownloadTask?, resume: Data?) {
        let (left, joined, file, next): ([Waiter], [Waiter], URL?, URLSessionDownloadTask?) = state.withLock { state in
            defer { refreshWaiting(&state) }
            guard let task, let live = state.live[key], live.task === task else { return ([], [], nil, nil) }
            state.ended.insert(task.taskIdentifier)
            if let resume { keep(resume: resume, for: key) }
            state.live[key] = nil
            guard !live.waiters.isEmpty else { return (live.leaving ?? [], [], nil, nil) }
            // A call that joined while the task stopped takes the file it finished with, or a task of its own.
            if let file = claimStaged(key) { return (live.leaving ?? [], Array(live.waiters.values), file, nil) }
            return (live.leaving ?? [], [], nil, start(key, live.waiters, in: &state))
        }
        deliverNotices()
        for waiter in left { waiter.end.resume(returning: .failure(.cancelled)) }
        if let file { deliver(.success((file, 200)), to: joined) }
        next?.resume()
    }

    private func keep(resume: Data, for key: String) {
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try? resume.write(to: resumeData(key), options: .atomic)
    }


    /// Makes the session at the first use and waits until the tasks an earlier run left are known.
    private func connect() async {
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            let (isReady, made): (Bool, URLSession?) = state.withLock { state in
                if state.isConnected { return (true, nil) }
                state.connecting.append(ready)
                guard state.session == nil else { return (false, nil) }
                sweep()
                let session = URLSession(configuration: makeConfiguration(), delegate: self, delegateQueue: queue)
                state.session = session
                return (false, session)
            }
            if isReady { ready.resume() }
            made?.getAllTasks { [self] tasks in adopt(tasks) }
        }
    }

    /// Files handed to a caller of an earlier run that never took them.
    private func sweep() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [] where name.hasPrefix(Self.arrivingPrefix) {
            try? FileManager.default.removeItem(at: staging.appending(path: name))
        }
    }

    /// The session lists a task an earlier run left until this process has heard its end, a finished one
    /// too: each is taken, so a download asked for meanwhile waits for that end instead of starting again.
    private func adopt(_ tasks: [URLSessionTask]) {
        let (waiting, suspended): ([CheckedContinuation<Void, Never>], [URLSessionTask]) = state.withLock { state in
            var suspended = [URLSessionTask]()
            for case let task as URLSessionDownloadTask in tasks {
                guard let key = task.taskDescription, state.live[key] == nil, !state.ended.contains(task.taskIdentifier) else { continue }
                state.live[key] = Live(task: task, isAdopted: true)
                if task.state == .suspended { suspended.append(task) }
            }
            state.isConnected = true
            defer { state.connecting = [] }
            return (state.connecting, suspended)
        }
        for task in suspended { task.resume() }
        for ready in waiting { ready.resume() }
    }


    func handleEvents(for identifier: String) async -> Bool {
        guard identifier == self.identifier else { return false }
        await connect()
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { handled in
                let now = state.withLock { state in
                    if Task.isCancelled { return true }
                    if state.eventsHandled {
                        state.eventsHandled = false
                        return true
                    }
                    state.awaitingEvents[id] = handled
                    return false
                }
                if now { handled.resume() }
            }
        } onCancel: {
            state.withLock { $0.awaitingEvents.removeValue(forKey: id) }?.resume()
        }
        return true
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let waiting = state.withLock { state in
            defer { state.awaitingEvents = [:] }
            state.eventsHandled = state.awaitingEvents.isEmpty
            return Array(state.awaitingEvents.values)
        }
        for handled in waiting { handled.resume() }
    }


    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64,
    ) {
        guard let key = downloadTask.taskDescription else { return }
        let waiters = state.withLock { state in
            state.live[key].flatMap { $0.task === downloadTask ? Array($0.waiters.values) : nil } ?? []
        }
        for waiter in waiters { waiter.received(totalBytesWritten) }
    }

    /// The system's file is gone when this returns, so it moves into `staging` here, under a name no download asks for.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let kept = arriving()
        let arrival: Arrival
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: kept)
            arrival = .file(kept, status: (downloadTask.response as? HTTPURLResponse)?.statusCode)
        } catch {
            arrival = .lost(error.localizedDescription)
        }
        state.withLock { state in
            state.arrived[downloadTask.taskIdentifier] = arrival
            // A new event starts a new batch, which an earlier batch's end does not cover.
            state.eventsHandled = false
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let key = task.taskDescription else { return }
        let (waiters, outcome, next): ([Waiter], Outcome?, URLSessionDownloadTask?) = state.withLock { state in
            defer { refreshWaiting(&state) }
            let arrival = state.arrived.removeValue(forKey: task.taskIdentifier)
            state.eventsHandled = false
            // `stopped` has ended it: its resume data is kept, or already used by the task after it.
            guard state.ended.insert(task.taskIdentifier).inserted else {
                discard(arrival)
                return ([], nil, nil)
            }
            let live = state.live[key].flatMap { $0.task === task ? $0 : nil }
            if let error {
                discard(arrival)
                if let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data { keep(resume: resume, for: key) }
            }
            // `stopped` ends the calls of a task cancelled for its resume data.
            if live?.leaving != nil {
                if error == nil { stage(arrival, under: key) }
                return ([], nil, nil)
            }
            if live != nil { state.live[key] = nil }
            guard let live, !live.waiters.isEmpty else {
                if error == nil { stage(arrival, under: key) }
                return ([], nil, nil)
            }
            let waiters = Array(live.waiters.values)
            if let error {
                // What ended a task of an earlier run, a force-quit above all, is not this call's failure: it carries on.
                if live.isAdopted, let next = start(key, live.waiters, in: &state) { return ([], nil, next) }
                return (waiters, .failure(URLSessionDownloader.failure(error)), nil)
            }
            switch arrival {
            // A download resumed part-way answers 206 for a file that is whole.
            case .file(let file, let status): return (waiters, .success((file, status == 206 ? 200 : status)), nil)
            case .lost(let reason): return (waiters, .failure(.failed(reason)), nil)
            case nil: return (waiters, .failure(.failed("The download ended without a file.")), nil)
            }
        }
        deliverNotices()
        next?.resume()
        if let outcome { deliver(outcome, to: waiters) }
    }

    /// The first call takes the file; any other that asked for the same address gets a copy.
    /// The copies are made before the first call resumes, since it may move the file at once.
    private func deliver(_ outcome: Outcome, to waiters: [Waiter]) {
        guard let firstWaiter = waiters.first else { return }
        guard case .success(let first) = outcome else {
            for waiter in waiters { waiter.end.resume(returning: outcome) }
            return
        }
        let others: [(Waiter, Outcome)] = waiters.dropFirst().map { waiter in
            let copy = arriving()
            do {
                try FileManager.default.copyItem(at: first.file, to: copy)
                return (waiter, .success((copy, first.status)))
            } catch {
                return (waiter, .failure(.failed(error.localizedDescription)))
            }
        }
        firstWaiter.end.resume(returning: outcome)
        for (waiter, copy) in others { waiter.end.resume(returning: copy) }
    }

    /// Keeps a whole file under its key for the download that asks next; an answer that is no file is dropped.
    private func stage(_ arrival: Arrival?, under key: String) {
        guard case .file(let file, let status) = arrival else { return }
        guard status.map({ (200..<300).contains($0) }) ?? true else { return discard(arrival) }
        try? FileManager.default.removeItem(at: staged(key))
        try? FileManager.default.moveItem(at: file, to: staged(key))
    }

    private func discard(_ arrival: Arrival?) {
        if case .file(let file, _) = arrival { try? FileManager.default.removeItem(at: file) }
    }
}

extension DownloadPolicy {
    // A request's own setting overrides its session's, so the standard policy leaves both as the host made them.
    func shaped(_ request: URLRequest) -> URLRequest {
        guard !allowsExpensiveNetworks else { return request }
        var request = request
        request.allowsExpensiveNetworkAccess = false
        request.allowsCellularAccess = false
        return request
    }
}
