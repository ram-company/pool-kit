#if DEBUG
import Foundation
import Synchronization

// MARK: - TextModelPrepStatsCenter

/// DEBUG-only sink for on-device text-model preparation timing. The embedding
/// engine writes load/warm-up timings here and developer UI observes them. A
/// process-global so the actor-isolated engine can publish without DI plumbing;
/// compiled out of release builds.
public final class TextModelPrepStatsCenter: Sendable {

    // MARK: Static Properties

    public static let shared = TextModelPrepStatsCenter()

    // MARK: Computed Properties

    public var current: TextModelPrepStats? {
        latest.withLock { $0 }
    }

    // MARK: Properties

    private let latest = Mutex<TextModelPrepStats?>(nil)
    private let continuations = Mutex<[UUID: AsyncStream<TextModelPrepStats>.Continuation]>([:])

    // MARK: Lifecycle

    private init() { }

    // MARK: Functions

    /// Emits the most recent stats first (if any), then every later update.
    public func updates() -> AsyncStream<TextModelPrepStats> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            if let current = latest.withLock({ $0 }) {
                continuation.yield(current)
            }
            continuations.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.continuations.withLock { $0[id] = nil }
            }
        }
    }

    func recordTextModelLoad(loadMs: Int, prepareMs: Int, computeUnits: String) {
        let stats = TextModelPrepStats(
            loadMs: loadMs,
            prepareMs: prepareMs,
            warmupMs: nil,
            warmupSecondMs: nil,
            computeUnits: computeUnits,
        )
        latest.withLock { $0 = stats }
        broadcast(stats)
    }

    func recordTextModelWarmup(warmupMs: Int, warmupSecondMs: Int, computeUnits: String) {
        let stats = latest.withLock { value -> TextModelPrepStats in
            var updated = value ?? TextModelPrepStats(
                loadMs: 0,
                prepareMs: 0,
                warmupMs: nil,
                warmupSecondMs: nil,
                computeUnits: computeUnits,
            )
            updated.warmupMs = warmupMs
            updated.warmupSecondMs = warmupSecondMs
            updated.computeUnits = computeUnits
            value = updated
            return updated
        }
        broadcast(stats)
    }

    private func broadcast(_ stats: TextModelPrepStats) {
        let activeContinuations = continuations.withLock { Array($0.values) }
        for continuation in activeContinuations {
            continuation.yield(stats)
        }
    }
}
#endif
