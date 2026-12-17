#if os(iOS) || os(visionOS)
@preconcurrency import BackgroundTasks
public import Foundation
@_spi(PoolCLI) public import PoolScheduling
import Synchronization
import UIKit

/// PoolKit's scheduler on BackgroundTasks: processing tasks, which the system runs while the device
/// is idle and ends when the person picks it up.
@_spi(PoolCLI) public final class SystemBackgroundScheduler: BackgroundScheduler {
    private let bundle: Bundle

    public init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    public var bundleIdentifier: String? { bundle.bundleIdentifier }

    public func register(_ identifier: String, handler: @escaping @Sendable (any BackgroundWake) -> Void) throws(SchedulingError) {
        if let missing = BackgroundTaskEntries.missing(for: identifier, in: bundle.infoDictionary ?? [:]) { throw missing }
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            handler(SystemWake(task: task))
        }
        guard registered else {
            throw .registrationRefused("BGTaskScheduler refused \(identifier): register it once, before the app finishes launching.")
        }
    }

    public func submit(_ request: MaintenanceRequest) async throws(SchedulingError) {
        let task = BGProcessingTaskRequest(identifier: request.identifier)
        task.earliestBeginDate = request.earliestBegin
        task.requiresExternalPower = request.requiresExternalPower
        task.requiresNetworkConnectivity = false
        do {
            if #available(iOS 27, visionOS 27, *) {
                try await BGTaskScheduler.shared.submitTaskRequest(task)
            } else {
                try BGTaskScheduler.shared.submit(task)
            }
        } catch let error as BGTaskScheduler.Error {
            throw switch error.code {
            case .notPermitted: .notPermitted(request.identifier)
            case .tooManyPendingTaskRequests: .tooManyPending
            case .unavailable: .unavailable
            default: .rejected(error.localizedDescription)
            }
        } catch {
            throw .rejected(error.localizedDescription)
        }
    }

    public func cancel(_ identifier: String) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    @discardableResult public func onActivation(_ handler: @escaping @Sendable () -> Void) -> ActivationObservation {
        let token = ObserverToken(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in handler() })
        return ActivationObservation { NotificationCenter.default.removeObserver(token.object) }
    }

    public var isAppActive: Bool {
        get async { await MainActor.run { UIApplication.shared.applicationState == .active } }
    }

    public func wrapUpTime(for name: String) async -> (any BackgroundWake)? {
        // Begun on the main thread, where the system calls the expiration handler: it cannot run before the task id is stored.
        await MainActor.run {
            let time = WrapUpTime(name: name, application: UIApplication.shared)
            return time.begin() ? time : nil
        }
    }
}

/// A notification observer's token, which is only ever handed back to `NotificationCenter`, a thread-safe call.
private final class ObserverToken: @unchecked Sendable {
    let object: any NSObjectProtocol

    init(_ object: any NSObjectProtocol) {
        self.object = object
    }
}

/// Background time from UIKit for work begun in the foreground, ended exactly once.
final class WrapUpTime: BackgroundWake {
    let identifier: String
    private let application: UIApplication
    private let expiry = Expiry()
    private let task = Mutex(UIBackgroundTaskIdentifier.invalid)

    init(name: String, application: UIApplication) {
        identifier = name
        self.application = application
    }

    /// False when the app cannot run in the background at all.
    func begin() -> Bool {
        let begun = application.beginBackgroundTask(withName: identifier) { [self] in
            // On the main thread, and the app is suspended once it returns: handlers let go at once, or within a bounded wait.
            expiry.expire()
            end()
        }
        task.withLock { $0 = begun }
        return begun != .invalid
    }

    func onExpiry(_ handler: @escaping @Sendable () -> Void) { expiry.add(handler) }

    func complete(success: Bool) { end() }

    private func end() {
        guard expiry.complete() else { return }
        application.endBackgroundTask(task.withLock { $0 })
    }
}

/// A granted task that ends exactly once, whether it completes or the system takes the time back.
final class SystemWake: BackgroundWake, @unchecked Sendable {
    private let task: BGTask
    private let expiry = Expiry()

    init(task: BGTask) {
        self.task = task
        task.expirationHandler = { [expiry] in expiry.expire() }
    }

    var identifier: String { task.identifier }

    func onExpiry(_ handler: @escaping @Sendable () -> Void) { expiry.add(handler) }

    func complete(success: Bool) {
        guard expiry.complete() else { return }
        task.expirationHandler = nil
        task.setTaskCompleted(success: success)
    }
}
#endif
