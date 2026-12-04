import Foundation

// MARK: - CategoryLabel

/// A photo's category from the classifier head, with the SigLIP zero-shot vote beside it.
public struct CategoryLabel: Sendable, Hashable {
    public let category: String
    public let confidence: Float
    public let margin: Float
    public let zeroShotCategory: String?

    /// The category-album gate `SearchStore.enrichedCategoryGroups` applies in SQL: a confident head
    /// label, or the head and the zero-shot vote agreeing above a lower floor.
    public func joinsAlbum(options: CategoryGroupingOptions = .default) -> Bool {
        guard !options.excludedCategories.contains(category) else {
            return false
        }
        return (confidence >= options.minimumConfidence && margin >= options.minimumMargin)
            || (zeroShotCategory == category && confidence >= options.agreementMinimumConfidence)
    }
}

// MARK: - CategoryLabeler

/// Labels SigLIP image embeddings the way the app's category pools do, for hosts that keep their own
/// store (the `pool` CLI). The head is the downloadable `category_classifier` asset.
@EmbeddingActor
public final class CategoryLabeler {

    // MARK: Static Properties

    /// Changes when the zero-shot prompts change; stored labels with another revision are stale.
    public nonisolated static let zeroShotRevision = CategoryPrompts.revision

    public nonisolated static let maxBatchSize = CategoryClassifier.maxBatchSize

    // MARK: Properties

    private let embedder: Embedder
    private let classifier: CategoryClassifier
    /// The build in flight or done: a second call arriving while the first awaits shares it.
    private var scorer: Task<ZeroShotScorer, any Error>?

    // MARK: Lifecycle

    public nonisolated init(embedder: Embedder) {
        self.embedder = embedder
        classifier = CategoryClassifier(inferenceScheduler: embedder.inferenceScheduler)
    }

    // MARK: Functions

    public func label(_ embeddings: [[Float]], modelVersion: Int) async throws -> [CategoryLabel] {
        let predictions = try await classifier.classify(embeddings, modelVersion: modelVersion)
        guard predictions.count == embeddings.count else {
            throw SearchError.embeddingUnavailable
        }
        let votes = try await zeroShotScorer().scoreBatch(embeddings)
        return predictions.indices.map { index in
            CategoryLabel(
                category: predictions[index].category,
                confidence: predictions[index].confidence,
                margin: predictions[index].margin,
                zeroShotCategory: votes[index]?.category,
            )
        }
    }

    /// Without the text model the zero-shot vote is left out, as in `CategoryIndexer`.
    private func zeroShotScorer() async throws -> ZeroShotScorer {
        if let scorer {
            return try await scorer.value
        }
        let embedder = embedder
        let build = Task { @EmbeddingActor () async throws -> ZeroShotScorer in
            do {
                return try await ZeroShotScorer.make(embedder: embedder, concepts: CategoryPrompts.concepts)
            } catch EmbedderError.modelResourcesMissing, EmbedderError.tokenizerResourcesMissing {
                return .empty
            }
        }
        scorer = build
        do {
            let built = try await build.value
            // Built before the text model arrived: not kept, so the votes return once it is installed.
            if built.isEmpty, scorer == build {
                scorer = nil
            }
            return built
        } catch {
            // A failed build is not kept, so the next call tries again; a newer one in flight stays.
            if scorer == build {
                scorer = nil
            }
            throw error
        }
    }
}
