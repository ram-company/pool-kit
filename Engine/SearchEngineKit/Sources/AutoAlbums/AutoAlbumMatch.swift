import Foundation

// MARK: - AutoAlbumMatch

/// A candidate photo that cleared the matching gates, best-first by score.
public struct AutoAlbumMatch: Sendable {

    public let localIdentifier: String
    public let score: Float

    public init(localIdentifier: String, score: Float) {
        self.localIdentifier = localIdentifier
        self.score = score
    }
}
