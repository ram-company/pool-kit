import Foundation

// MARK: - SearchDocumentIndexOptions

public struct SearchDocumentIndexOptions: Equatable, Sendable {
    public let recencyWeight: Double
    public let recencyBoostWindowDays: Double
    public let textScoreSaturationK: Double

    public init(recencyWeight: Double = 0.05,
                recencyBoostWindowDays: Double = 180,
                textScoreSaturationK: Double = 1.0) {
        self.recencyWeight = recencyWeight
        self.recencyBoostWindowDays = recencyBoostWindowDays
        self.textScoreSaturationK = textScoreSaturationK
    }
}
