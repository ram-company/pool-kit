import Foundation

// MARK: - AutoAlbumMatchingOptions

/// Gates deciding when a photo embedding matches an auto-album prototype.
/// Defaults favor precision; calibrate the floors in the Processing benchmark
/// app before loosening them.
public struct AutoAlbumMatchingOptions: Sendable {

    public static let `default` = AutoAlbumMatchingOptions(
        absoluteScoreFloor: 0.12,
        contrastMargin: 0.02,
        calibrationQuantile: 0.25,
        minimumMemberEmbeddings: 4,
        maximumCentroidMembers: 128,
        textPrototypeWeight: 0.5,
        maximumMatches: 200,
    )

    /// Minimum cosine against the album prototype for a candidate to match.
    /// The only gate while the album has too few members to calibrate from.
    public var absoluteScoreFloor: Float

    /// How clearly a candidate must beat the generic "Other" prototype, so
    /// screens matching nothing in particular never win an album by default.
    public var contrastMargin: Float

    /// Quantile of the manual members' own prototype scores used as the calibrated
    /// threshold once enough members exist. 0.25 admits candidates scoring at
    /// least as well as the album's weaker quartile.
    public var calibrationQuantile: Float

    /// Manual-member embeddings required before the centroid joins the prototype
    /// and the threshold calibrates from their self-scores.
    public var minimumMemberEmbeddings: Int

    /// Most-recent manual members contributing to the centroid, bounding
    /// prototype work for huge albums.
    public var maximumCentroidMembers: Int

    /// Text-prototype share in the blended prototype; the manual-member centroid
    /// carries the remainder.
    public var textPrototypeWeight: Float

    /// Cap on matches returned per pass, bounding the damage of a
    /// miscalibrated prototype. Capped passes retain their starting watermark.
    public var maximumMatches: Int

    public init(absoluteScoreFloor: Float,
                contrastMargin: Float,
                calibrationQuantile: Float,
                minimumMemberEmbeddings: Int,
                maximumCentroidMembers: Int,
                textPrototypeWeight: Float,
                maximumMatches: Int) {
        self.absoluteScoreFloor = absoluteScoreFloor
        self.contrastMargin = contrastMargin
        self.calibrationQuantile = calibrationQuantile
        self.minimumMemberEmbeddings = minimumMemberEmbeddings
        self.maximumCentroidMembers = maximumCentroidMembers
        self.textPrototypeWeight = textPrototypeWeight
        self.maximumMatches = maximumMatches
    }
}
