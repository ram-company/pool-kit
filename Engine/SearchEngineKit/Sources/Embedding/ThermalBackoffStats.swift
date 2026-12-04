import Foundation

// MARK: - ThermalBackoffStats

public struct ThermalBackoffStats: Equatable, Sendable {

    // MARK: Properties

    public let count: Int
    public let totalMs: Int

    // MARK: Lifecycle

    public init(count: Int, totalMs: Int) {
        self.count = count
        self.totalMs = totalMs
    }

    public func subtracting(_ baseline: ThermalBackoffStats) -> ThermalBackoffStats {
        ThermalBackoffStats(count: count - baseline.count, totalMs: totalMs - baseline.totalMs)
    }

    // MARK: Functions

    func recordingBackoff(milliseconds: Int) -> ThermalBackoffStats {
        ThermalBackoffStats(count: count + 1, totalMs: totalMs + milliseconds)
    }

}
