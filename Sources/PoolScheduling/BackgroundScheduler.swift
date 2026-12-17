public import Foundation
import Synchronization

/// What PoolKit asks of the system that wakes an app in the background: one task id it registers at
/// launch, requests for that id, and the wakes the system grants.
@_spi(PoolCLI) public protocol BackgroundScheduler: Sendable {
    /// The app's bundle id, which task ids are made from; nil outside an app bundle.
    var bundleIdentifier: String? { get }
    /// Makes `identifier` launchable, with `handler` run for each wake. Before the app finishes
    /// launching, once per identifier: the system ends an app that registers one twice.
    func register(_ identifier: String, handler: @escaping @Sendable (any BackgroundWake) -> Void) throws(SchedulingError)
    /// Asks for a wake of `request.identifier`, replacing a request for it that has not run.
    func submit(_ request: MaintenanceRequest) async throws(SchedulingError)
    /// Drops the request for `identifier` that has not run; other ids are left as they are.
    func cancel(_ identifier: String)
    /// `handler` runs each time the app becomes active, until the observation is cancelled.
    @discardableResult func onActivation(_ handler: @escaping @Sendable () -> Void) -> ActivationObservation
    /// Whether the app is in the foreground and active now.
    var isAppActive: Bool { get async }
    /// Asks for time to finish work begun in the foreground, should the person leave the app meanwhile;
    /// ask before the work starts. It expires when the app is about to be suspended, and is completed when
    /// the work has let go of its files. Nil where the system has none to give.
    func wrapUpTime(for name: String) async -> (any BackgroundWake)?
}

/// A request for one maintenance wake. It never asks for the network: a wake reads what is on the device.
@_spi(PoolCLI) public struct MaintenanceRequest: Sendable, Hashable {
    public var identifier: String
    /// No wake before this.
    public var earliestBegin: Date
    public var requiresExternalPower: Bool

    public init(identifier: String, earliestBegin: Date, requiresExternalPower: Bool) {
        self.identifier = identifier
        self.earliestBegin = earliestBegin
        self.requiresExternalPower = requiresExternalPower
    }
}

/// Time the system granted: a wake for one request, or the time to wrap up before a suspension.
@_spi(PoolCLI) public protocol BackgroundWake: AnyObject, Sendable {
    var identifier: String { get }
    /// Adds `handler`, which runs once when the system takes the time back, after the handlers added before it.
    /// One added once the time ran out runs at once; one given back before it ran out never runs any.
    func onExpiry(_ handler: @escaping @Sendable () -> Void)
    /// Gives the time back. Only the first call counts.
    func complete(success: Bool)
}

/// Every handler of one grant's expiry, each run once, in the order added: the one place a grant's expiry fans out.
package final class Expiry: Sendable {
    private struct State {
        var handlers = [@Sendable () -> Void]()
        var expired = false
        var completed = false
    }

    private let state = Mutex(State())

    package init() {}

    /// Adds `handler`; one added after the time ran out runs at once, and none runs once the time was given back unexpired.
    package func add(_ handler: @escaping @Sendable () -> Void) {
        let runsNow = state.withLock { state in
            if state.expired { return true }
            if !state.completed { state.handlers.append(handler) }
            return false
        }
        if runsNow { handler() }
    }

    /// Runs every handler added so far, once; nothing after the time was given back or a first expiry.
    package func expire() {
        let handlers = state.withLock { state -> [@Sendable () -> Void] in
            guard !state.completed, !state.expired else { return [] }
            state.expired = true
            defer { state.handlers = [] }
            return state.handlers
        }
        for handler in handlers { handler() }
    }

    /// Marks the time given back; true the first time.
    package func complete() -> Bool {
        state.withLock { state in
            defer {
                state.completed = true
                state.handlers = []
            }
            return !state.completed
        }
    }
}

/// Why the system would not take a registration or a request.
public enum SchedulingError: Error, Sendable, Hashable {
    /// The app's Info.plist lacks this entry: under `key`, the value `value`.
    case missingInfoPlistEntry(key: String, value: String)
    /// The system refused the registration: it came after the app finished launching, or twice.
    case registrationRefused(String)
    /// The app may not schedule background work: Background App Refresh is off, or it runs where
    /// there is no scheduler (a Mac, an extension).
    case unavailable
    /// The id is not one the app's Info.plist permits.
    case notPermitted(String)
    /// Too many requests of this kind are pending for the app.
    case tooManyPending
    /// Any other refusal, in the system's words.
    case rejected(String)
}

/// The Info.plist entries a background task id needs, checked before the system is asked.
@_spi(PoolCLI) public enum BackgroundTaskEntries: Sendable {
    public static let permittedIdentifiersKey = "BGTaskSchedulerPermittedIdentifiers"
    public static let backgroundModesKey = "UIBackgroundModes"
    public static let processingMode = "processing"

    /// False in an app extension, which has no `UIApplication` and cannot submit background tasks.
    public static func runsBackgroundTasks(in bundle: Bundle) -> Bool {
        bundle.bundleURL.pathExtension != "appex"
    }

    /// The first entry `info` lacks for `identifier` to run as a processing task, or nil.
    public static func missing(for identifier: String, in info: [String: Any]) -> SchedulingError? {
        let permitted = info[permittedIdentifiersKey] as? [String] ?? []
        guard permitted.contains(identifier) else { return .missingInfoPlistEntry(key: permittedIdentifiersKey, value: identifier) }
        let modes = info[backgroundModesKey] as? [String] ?? []
        guard modes.contains(processingMode) else { return .missingInfoPlistEntry(key: backgroundModesKey, value: processingMode) }
        return nil
    }
}

/// What `onActivation` returns: its handler runs until `cancel()`, and never after.
@_spi(PoolCLI) public final class ActivationObservation: Sendable {
    private let removal: @Sendable () -> Void
    private let cancelled = Atomic(false)

    public init(removal: @escaping @Sendable () -> Void) {
        self.removal = removal
    }

    /// Stops the handler; once, however often it is called.
    public func cancel() {
        guard !cancelled.exchange(true, ordering: .acquiringAndReleasing) else { return }
        removal()
    }
}
