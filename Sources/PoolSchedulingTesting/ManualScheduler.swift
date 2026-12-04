import Foundation
@_spi(PoolCLI) public import PoolScheduling
import Synchronization

/// A scheduler a test drives: it checks the same Info.plist entries as the system adapter, keeps what
/// was registered, submitted and cancelled, and wakes, expires and activates on demand.
@_spi(PoolCLI) public final class ManualScheduler: BackgroundScheduler {
    public let bundleIdentifier: String?
    private let info: [String: [String]]
    private let state = Mutex(State())

    private struct State {
        var handlers = [String: @Sendable (any BackgroundWake) -> Void]()
        var pending = [String: MaintenanceRequest]()
        var submitted = [MaintenanceRequest]()
        var cancelled = [String]()
        var activations = [Int: @Sendable () -> Void]()
        var nextActivation = 0
        var refusal: SchedulingError?
        var wrapUps = [ManualWake]()
        var givesWrapUpTime = true
        var expiresWrapUpTime = false
        var givingWrapUpTime: (@Sendable () async -> Void)?
        var active = false
    }

    /// `info` stands for the app's Info.plist.
    public init(bundleIdentifier: String? = "com.example.photos", info: [String: [String]]) {
        self.bundleIdentifier = bundleIdentifier
        self.info = info
    }

    /// An Info.plist with every entry `identifier` needs.
    public static func permitting(_ identifier: String, bundleIdentifier: String = "com.example.photos") -> ManualScheduler {
        ManualScheduler(bundleIdentifier: bundleIdentifier, info: [
            BackgroundTaskEntries.permittedIdentifiersKey: [identifier],
            BackgroundTaskEntries.backgroundModesKey: [BackgroundTaskEntries.processingMode],
        ])
    }

    public func register(_ identifier: String, handler: @escaping @Sendable (any BackgroundWake) -> Void) throws(SchedulingError) {
        if let missing = BackgroundTaskEntries.missing(for: identifier, in: info) { throw missing }
        try state.withLock { state throws(SchedulingError) in
            guard state.handlers[identifier] == nil else { throw .registrationRefused("\(identifier) is registered already.") }
            state.handlers[identifier] = handler
        }
    }

    public func submit(_ request: MaintenanceRequest) async throws(SchedulingError) {
        try state.withLock { state throws(SchedulingError) in
            if let refusal = state.refusal { throw refusal }
            state.pending[request.identifier] = request
            state.submitted.append(request)
        }
    }

    public func cancel(_ identifier: String) {
        state.withLock { state in
            state.pending[identifier] = nil
            state.cancelled.append(identifier)
        }
    }

    @discardableResult public func onActivation(_ handler: @escaping @Sendable () -> Void) -> ActivationObservation {
        let key = state.withLock { state in
            defer { state.nextActivation += 1 }
            state.activations[state.nextActivation] = handler
            return state.nextActivation
        }
        return ActivationObservation { [weak self] in self?.state.withLock { _ = $0.activations.removeValue(forKey: key) } }
    }

    public func wrapUpTime(for name: String) async -> (any BackgroundWake)? {
        let (time, expired, giving) = state.withLock { state -> (ManualWake?, Bool, (@Sendable () async -> Void)?) in
            guard state.givesWrapUpTime else { return (nil, false, nil) }
            let time = ManualWake(identifier: name, endsOnExpiry: true)
            state.wrapUps.append(time)
            return (time, state.expiresWrapUpTime, state.givingWrapUpTime)
        }
        if expired { time?.expire() }
        await giving?()
        return time
    }

    /// Whether `wrapUpTime(for:)` gives any: a system that cannot run the app in the background gives none.
    public func giveWrapUpTime(_ gives: Bool) { state.withLock { $0.givesWrapUpTime = gives } }

    /// Whether time it gives has run out already, as when the app leaves just as work starts.
    public func expireWrapUpTimeWhenGiven(_ expires: Bool) { state.withLock { $0.expiresWrapUpTime = expires } }

    /// Runs `giving` before each wrap-up time is handed over, as the hop to the main actor that UIKit's takes.
    public func giveWrapUpTime(after giving: (@Sendable () async -> Void)?) { state.withLock { $0.givingWrapUpTime = giving } }

    /// Every later submit throws `error`; nil accepts them again.
    public func refuseSubmissions(_ error: SchedulingError?) { state.withLock { $0.refusal = error } }

    /// Puts a request that is not PoolKit's in the queue, as a host's own would be.
    public func addPending(_ request: MaintenanceRequest) { state.withLock { $0.pending[request.identifier] = request } }

    public var registered: Set<String> { state.withLock { Set($0.handlers.keys) } }
    public var pending: [String: MaintenanceRequest] { state.withLock { $0.pending } }
    public var submitted: [MaintenanceRequest] { state.withLock { $0.submitted } }
    public var cancelled: [String] { state.withLock { $0.cancelled } }
    /// The wrap-up times handed out, in order; expire one as the system does before it suspends the app.
    public var wrapUps: [ManualWake] { state.withLock { $0.wrapUps } }

    /// Runs the handler of `identifier` as the system would, taking its pending request; nil when nothing is registered.
    @discardableResult
    public func wake(_ identifier: String) -> ManualWake? {
        let handler = state.withLock { state in
            state.pending[identifier] = nil
            return state.handlers[identifier]
        }
        guard let handler else { return nil }
        let wake = ManualWake(identifier: identifier)
        handler(wake)
        return wake
    }

    /// Tells every observer the app became active.
    public func activate() {
        let handlers = state.withLock { state in
            state.active = true
            return state.activations.sorted { $0.key < $1.key }.map(\.value)
        }
        for handler in handlers { handler() }
    }

    /// The app leaves the foreground.
    public func deactivate() { state.withLock { $0.active = false } }

    public var isAppActive: Bool { get async { state.withLock { $0.active } } }

    /// The activation observers registered so far.
    public var activationObservers: Int { state.withLock { $0.activations.count } }
}

/// One wake or wrap-up time a test granted: it expires on demand and records how it completed.
@_spi(PoolCLI) public final class ManualWake: BackgroundWake {
    public let identifier: String
    private let expiry = Expiry()
    private let endsOnExpiry: Bool
    private let state = Mutex(State())

    private struct State {
        var completions = [Bool]()
        var waiters = [CheckedContinuation<Bool, Never>]()
    }

    /// Wrap-up time `endsOnExpiry`: the system ends it itself once its handlers ran.
    init(identifier: String, endsOnExpiry: Bool = false) {
        self.identifier = identifier
        self.endsOnExpiry = endsOnExpiry
    }

    /// A handler added after the time ran out runs at once, as the system's wrap-up time does.
    public func onExpiry(_ handler: @escaping @Sendable () -> Void) { expiry.add(handler) }

    public func complete(success: Bool) {
        _ = expiry.complete()
        let waiters = state.withLock { state in
            state.completions.append(success)
            defer { state.waiters = [] }
            return state.completions.count == 1 ? state.waiters : []
        }
        for waiter in waiters { waiter.resume(returning: success) }
    }

    /// Takes the time back, as the system does when it ends a wake.
    public func expire() {
        expiry.expire()
        if endsOnExpiry { _ = expiry.complete() }
    }

    /// Every call to `complete`, in order: a wake that ends once has one.
    public var completions: [Bool] { state.withLock { $0.completions } }

    /// Waits until the wake is completed, and says how.
    public func completed() async -> Bool {
        await withCheckedContinuation { continuation in
            let done: Bool? = state.withLock { state in
                if let first = state.completions.first { return first }
                state.waiters.append(continuation)
                return nil
            }
            if let done { continuation.resume(returning: done) }
        }
    }
}
