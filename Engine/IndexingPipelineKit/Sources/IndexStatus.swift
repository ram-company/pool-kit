public import Foundation

/// A persisted summary of local search indexing progress.
public nonisolated struct IndexStatus: Codable, Equatable, Sendable {

    public static let idle = IndexStatus(
        queuedCount: 0,
        indexedCount: 0,
        failedCount: 0,
        isProcessing: false,
        lastUpdatedAt: .distantPast,
    )

    public var progressFraction: Double {
        fraction(cappingDenominatorAt: total)
    }

    private var total: Int {
        let completedCount = indexedCount + failedCount
        let visibleTotal = completedCount + queuedCount
        let processingTotal = completedCount + (isProcessing ? 1 : 0)
        return max(visibleTotal, processingTotal)
    }

    public let queuedCount: Int
    public let indexedCount: Int
    public let failedCount: Int
    public let isProcessing: Bool
    public let lastUpdatedAt: Date

    public init(queuedCount: Int,
                indexedCount: Int,
                failedCount: Int,
                isProcessing: Bool,
                lastUpdatedAt: Date = Date()) {
        self.queuedCount = queuedCount
        self.indexedCount = indexedCount
        self.failedCount = failedCount
        self.isProcessing = isProcessing
        self.lastUpdatedAt = lastUpdatedAt
    }

    public func progressFraction(cappingDenominatorAt cap: Int) -> Double {
        fraction(cappingDenominatorAt: min(total, max(cap, 1)))
    }

    private func fraction(cappingDenominatorAt denominator: Int) -> Double {
        guard denominator > 0 else {
            return 0
        }
        return min(Double(indexedCount + failedCount) / Double(denominator), 1)
    }
}
