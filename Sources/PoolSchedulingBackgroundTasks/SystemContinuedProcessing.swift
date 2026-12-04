#if os(iOS)
@preconcurrency import BackgroundTasks
public import Foundation
@_spi(PoolCLI) public import PoolScheduling
import Synchronization

/// Continued processing on BackgroundTasks: the system keeps the work running after the person leaves the
/// app and shows its progress in a Live Activity, where they can stop it.
@available(iOS 26, *)
@_spi(PoolCLI) public final class SystemContinuedProcessing: ContinuedProcessing {
    /// How long the system may take to start a request it accepted before PoolKit gives up on it.
    static let startLimit: Duration = .seconds(5)

    private let bundle: Bundle

    public init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    public var bundleIdentifier: String? { bundle.bundleIdentifier }

    public func begin(_ request: ContinuedRequest) async throws(SchedulingError) -> any ContinuedTask {
        let prefix = request.identifier.split(separator: ".").dropLast().joined(separator: ".")
        if let missing = BackgroundTaskEntries.missing(continuedPrefix: prefix, in: bundle.infoDictionary ?? [:]) { throw missing }
        let started = Mutex<CheckedContinuation<Result<any ContinuedTask, SchedulingError>, Never>?>(nil)
        /// True when this answer is the one `begin` returns.
        let finish = { @Sendable (result: Result<any ContinuedTask, SchedulingError>) -> Bool in
            guard let continuation = started.withLock({ $0.take() }) else { return false }
            continuation.resume(returning: result)
            return true
        }
        // Each request has an id of its own, which may be registered after launch, so its handler never runs for another.
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: request.identifier, using: nil) { task in
            guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
            let continued = SystemContinuedTask(task: task)
            // A task that starts after PoolKit gave up on it ends at once.
            if !finish(.success(continued)) { continued.complete(success: false) }
        }
        guard registered else { throw .registrationRefused("BGTaskScheduler refused \(request.identifier).") }
        let result = await withCheckedContinuation { continuation in
            started.withLock { $0 = continuation }
            let submission = BGContinuedProcessingTaskRequest(identifier: request.identifier, title: request.title, subtitle: request.subtitle)
            // Started by a tap, it runs now or not at all: queued, it would start long after the person asked.
            submission.strategy = .fail
            do {
                try BGTaskScheduler.shared.submit(submission)
            } catch let error as BGTaskScheduler.Error {
                let refusal: SchedulingError = switch error.code {
                case .notPermitted: .notPermitted(request.identifier)
                case .tooManyPendingTaskRequests: .tooManyPending
                case .unavailable: .unavailable
                default: .rejected(error.localizedDescription)
                }
                _ = finish(.failure(refusal))
            } catch {
                _ = finish(.failure(.rejected(error.localizedDescription)))
            }
            Task {
                try? await Task.sleep(for: Self.startLimit)
                _ = finish(.failure(.rejected("The system did not start \(request.identifier) in time.")))
            }
        }
        switch result {
        case .success(let task):
            return task
        case .failure(let error):
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: request.identifier)
            throw error
        }
    }
}

/// A continued task that ends exactly once, whether it completes or the system takes the time back.
@available(iOS 26, *)
final class SystemContinuedTask: ContinuedTask, @unchecked Sendable {
    private let task: BGContinuedProcessingTask
    private let wake: SystemWake

    init(task: BGContinuedProcessingTask) {
        self.task = task
        wake = SystemWake(task: task)
    }

    var identifier: String { task.identifier }
    func onExpiry(_ handler: @escaping @Sendable () -> Void) { wake.onExpiry(handler) }
    func complete(success: Bool) { wake.complete(success: success) }

    /// Units per step, so a beat moves the bar by a sliver the person does not see.
    private static let scale: Int64 = 1000

    func report(completed: Int, total: Int, subtitle: String) {
        task.progress.totalUnitCount = Int64(max(total, 1)) * Self.scale
        // The bar never moves back: the system takes a task that shows no progress for stuck.
        task.progress.completedUnitCount = max(task.progress.completedUnitCount, Int64(completed) * Self.scale)
        if subtitle != task.subtitle { task.updateTitle(task.title, subtitle: subtitle) }
    }

    func beat() {
        let progress = task.progress
        if progress.totalUnitCount <= 0 { progress.totalUnitCount = Self.scale }
        let next = progress.completedUnitCount + 1
        // Within the step it is on: a beat never adds up to a step the work has not done.
        guard next % Self.scale != 0, next < progress.totalUnitCount else { return }
        progress.completedUnitCount = next
    }
}
#endif
