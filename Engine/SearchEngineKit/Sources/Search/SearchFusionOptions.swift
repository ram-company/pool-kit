import Foundation

// MARK: - SearchFusionOptions

public struct SearchFusionOptions: Equatable, Sendable {
    public var rrfK: Double
    public var visionWeight: Double
    public var textWeight: Double
    public var overlapBoost: Double
    public var rawScoreWeight: Double

    public init(rrfK: Double = 60,
                visionWeight: Double = 1.0,
                textWeight: Double = 1.35,
                overlapBoost: Double = 0.035,
                rawScoreWeight: Double = 0.001) {
        self.rrfK = rrfK
        self.visionWeight = visionWeight
        self.textWeight = textWeight
        self.overlapBoost = overlapBoost
        self.rawScoreWeight = rawScoreWeight
    }
}
