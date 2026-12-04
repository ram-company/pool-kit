import Foundation
@_spi(PoolCLI) public import PoolScheduling
import Synchronization

/// Continued processing a test drives: it checks the same Info.plist entry as the system adapter, starts
/// every request at once unless told to refuse, and hands out tasks that record what they reported.
@_spi(PoolCLI) public final class ManualContinuedProcessing: ContinuedProcessing {
    public let bundleIdentifier: String?
    private let info: [String: [String]]
    private let state = Mutex<(refusal: SchedulingError?, tasks: [ManualContinuedTask])>((nil, []))

    public init(bundleIdentifier: String? = "com.example.photos", info: [String: [String]]) {
        self.bundleIdentifier = bundleIdentifier
        self.info = info
    }

    /// An Info.plist that permits PoolKit's first-index ids.
    public static func permitting(prefix: String, bundleIdentifier: String = "com.example.photos") -> ManualContinuedProcessing {
        ManualContinuedProcessing(bundleIdentifier: bundleIdentifier, info: [BackgroundTaskEntries.permittedIdentifiersKey: [prefix + ".*"]])
    }

    public func begin(_ request: ContinuedRequest) async throws(SchedulingError) -> any ContinuedTask {
        let prefix = request.identifier.split(separator: ".").dropLast().joined(separator: ".")
        if let missing = BackgroundTaskEntries.missing(continuedPrefix: prefix, in: info) { throw missing }
        return try state.withLock { state throws(SchedulingError) in
            if let refusal = state.refusal { throw refusal }
            let task = ManualContinuedTask(request: request)
            state.tasks.append(task)
            return task
        }
    }

    /// Every later request is refused with `error`, as when the system has no room; nil starts them again.
    public func refuse(_ error: SchedulingError?) { state.withLock { $0.refusal = error } }

    public var tasks: [ManualContinuedTask] { state.withLock { $0.tasks } }
}

/// A continued task a test granted: it expires on demand and keeps every report.
@_spi(PoolCLI) public final class ManualContinuedTask: ContinuedTask {
    public let request: ContinuedRequest
    private let wake: ManualWake
    public typealias Report = (completed: Int, total: Int, subtitle: String)
    private let state = Mutex<(reports: [Report], beats: [Int], waiting: [(matches: @Sendable (Report) -> Bool, continuation: CheckedContinuation<Void, Never>)])>(([], [], []))

    init(request: ContinuedRequest) {
        self.request = request
        wake = ManualWake(identifier: request.identifier)
    }

    public var identifier: String { request.identifier }
    public func onExpiry(_ handler: @escaping @Sendable () -> Void) { wake.onExpiry(handler) }
    public func complete(success: Bool) { wake.complete(success: success) }
    public func report(completed: Int, total: Int, subtitle: String) {
        let report = (completed, total, subtitle)
        let met = state.withLock { state in
            state.reports.append(report)
            let met = state.waiting.filter { $0.matches(report) }
            state.waiting.removeAll { $0.matches(report) }
            return met
        }
        for waiter in met { waiter.continuation.resume() }
    }

    public func beat() { state.withLock { $0.beats.append($0.reports.count) } }

    /// Returns once a report that `matches` has been made, at once when one already was.
    public func reported(where matches: @escaping @Sendable (Report) -> Bool) async {
        await withCheckedContinuation { continuation in
            let met = state.withLock { state in
                if state.reports.contains(where: matches) { return true }
                state.waiting.append((matches, continuation))
                return false
            }
            if met { continuation.resume() }
        }
    }

    /// The person stops it from the system's progress, or the system takes it back.
    public func expire() { wake.expire() }
    public var completions: [Bool] { wake.completions }
    public func completed() async -> Bool { await wake.completed() }
    public var reports: [Report] { state.withLock { $0.reports } }
    /// For each beat, how many reports came before it.
    public var beats: [Int] { state.withLock { $0.beats } }
}
