#if DEBUG
import Foundation

// MARK: - TextModelPrepStats

/// DEBUG-only snapshot of on-device text-model preparation timing, surfaced to
/// developer UI (the search debug readout). Compiled out of release builds.
public struct TextModelPrepStats: Sendable, Equatable {

    // MARK: Computed Properties

    /// One-line readout, e.g.
    /// `text model · load 210ms · prep 240ms · warm 23000ms · 2nd 40ms · foreground (.all)`.
    public var displayText: String {
        var parts = ["load \(loadMs)ms", "prep \(prepareMs)ms"]
        if let warmupMs {
            parts.append("warm \(warmupMs)ms")
        }
        if let warmupSecondMs {
            parts.append("2nd \(warmupSecondMs)ms")
        }
        parts.append(computeUnits)
        return "text model · " + parts.joined(separator: " · ")
    }

    // MARK: Properties

    public var loadMs: Int
    public var prepareMs: Int
    /// First `prediction` after load — captures one-time device specialization.
    public var warmupMs: Int?
    /// Second `prediction` (distinct input, cache-miss) — steady-state latency.
    /// A large `warmupMs` with a small `warmupSecondMs` means the cost is
    /// one-time specialization, not per-query inference.
    public var warmupSecondMs: Int?
    public var computeUnits: String

    // MARK: Lifecycle

    public init(loadMs: Int,
                prepareMs: Int,
                warmupMs: Int?,
                warmupSecondMs: Int?,
                computeUnits: String) {
        self.loadMs = loadMs
        self.prepareMs = prepareMs
        self.warmupMs = warmupMs
        self.warmupSecondMs = warmupSecondMs
        self.computeUnits = computeUnits
    }
}
#endif
