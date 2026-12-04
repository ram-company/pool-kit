public import Foundation

// MARK: - AutoAlbumMatchResult

/// Outcome of one matching pass. `scoredThrough` is the latest embedding
/// `updatedAt` fully consumed - the caller persists it as the next incremental
/// watermark only after the matches have been applied. A capped result keeps
/// the starting watermark so overflow matches remain eligible next pass.
public struct AutoAlbumMatchResult: Sendable {

    public let matches: [AutoAlbumMatch]
    public let scoredThrough: Date?
    public let corpusSignature: String
    /// How many candidates the pass scored, members and tombstones excluded.
    public let scoredCount: Int

    public init(matches: [AutoAlbumMatch], scoredThrough: Date?, corpusSignature: String, scoredCount: Int = 0) {
        self.matches = matches
        self.scoredThrough = scoredThrough
        self.corpusSignature = corpusSignature
        self.scoredCount = scoredCount
    }

    static func finalized(matches: [AutoAlbumMatch],
                          maximumMatches: Int,
                          startingWatermark: Date?,
                          scannedThrough: Date?,
                          corpusSignature: String,
                          scoredCount: Int = 0) -> Self {
        let sortedMatches = matches.sorted { $0.score > $1.score }
        let limit = max(0, maximumMatches)
        let isCapped = sortedMatches.count > limit
        return Self(
            matches: isCapped ? Array(sortedMatches.prefix(limit)) : sortedMatches,
            scoredThrough: isCapped ? startingWatermark : scannedThrough,
            corpusSignature: corpusSignature,
            scoredCount: scoredCount,
        )
    }
}
