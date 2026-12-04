import Foundation

// MARK: - SearchResult

/// A single ranked hit from a local search. Identifies a PhotoKit asset by
/// its local identifier and carries the similarity score.
///
/// Callers fetch any presentation metadata (pixel dimensions, creation date)
/// directly from PhotoKit via `PHAsset.fetchAssets(withLocalIdentifiers:options:)`.
public struct SearchResult: Equatable, Identifiable, Sendable {
    public let id: String
    public let score: Float

    public init(id: String, score: Float) {
        self.id = id
        self.score = score
    }
}
