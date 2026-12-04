import Foundation
import SQLiteData

// MARK: - SearchAssetRow

@Table("poolLocalSearchAssets")
struct SearchAssetRow: Equatable, Identifiable, Sendable {
    @Column(primaryKey: true)
    var id: String
    var localIdentifier: String
    var pixelWidth: Int
    var pixelHeight: Int
    var creationDate: Date?
    var modificationDate: Date?
    var indexedAt: Date?
    var corpusSignature: String
    var failureReason: String?
}

// MARK: - SearchEmbeddingRow

@Table("poolLocalSearchEmbeddings")
struct SearchEmbeddingRow: Equatable, Identifiable, Sendable {
    @Column(primaryKey: true)
    var id: String
    var vector: Data
    var dimension: Int
    var corpusSignature: String
    var updatedAt: Date
}

// MARK: - CategoryRow

/// On-device category label for a photo, produced by the classifier head over the
/// photo's stored SigLIP embedding. Keyed by `localIdentifier`.
///
/// - `confidence` is the top-1 softmax probability; `margin` is top-1 minus
///   top-2 - both feed the conservative gate that decides whether the label is
///   trustworthy enough to surface in an automatic album.
/// - `modelVersion` is the installed classifier asset version, so a head bump
///   re-classifies rows produced by an older version.
/// - `corpusSignature` ties the label to the embedding space it was computed in;
///   if the image encoder changes and embeddings are rebuilt, the stale label is
///   recognizable and re-classified.
@Table("poolLocalSearchTileCategories")
struct CategoryRow: Equatable, Identifiable, Sendable {
    @Column(primaryKey: true)
    var id: String
    var category: String
    var confidence: Double
    var margin: Double
    var modelVersion: Int
    var corpusSignature: String
    var updatedAt: Date
    /// SigLIP zero-shot second opinion; head/zero-shot agreement feeds the
    /// grouping recall gate. Nil when the text model was unavailable.
    var zeroShotCategory: String?
    var zeroShotTopScore: Double?
    var zeroShotMargin: Double?
    /// Prompt revision the zero-shot columns were computed with, so a prompt
    /// change re-scores the photo.
    var zeroShotRevision: Int?
}

// MARK: - SearchAssetIndexStateRow

@Table("poolLocalSearchAssetIndexStates")
struct SearchAssetIndexStateRow: Equatable, Identifiable, Sendable {
    @Column(primaryKey: true)
    var id: String
    var localIdentifier: String
    var state: SearchIndexState
    var corpusSignature: String
    var failureReason: String?
    var leaseOwner: String?
    var leaseExpiresAt: Date?
    var attemptCount: Int
    var nextAttemptAt: Date?
    var updatedAt: Date
}
