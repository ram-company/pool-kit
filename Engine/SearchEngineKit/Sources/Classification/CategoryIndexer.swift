import Foundation

// MARK: - CategoryIndexer

/// Drives the category-classification pass: pulls indexed photo embeddings that
/// still need a label, runs them through the classifier head, and persists the
/// results. Runs as a decoupled pass over stored embeddings (not a stage in the
/// indexing pipeline) so it can also label photos that were embedded before the
/// head was downloaded and re-label everything when the head version bumps.
///
/// Alongside each head prediction it scores the photo with SigLIP zero-shot
/// prompts and persists both votes; grouping treats head/zero-shot agreement
/// as a second vote that rescues lower-confidence head labels.
///
/// The caller cancels and replaces stale passes. Core ML prediction also runs
/// through the embedder's inference scheduler, so cancellation and actor
/// reentrancy cannot overlap model execution.
@EmbeddingActor
final class CategoryIndexer {

    // MARK: Static Properties

    /// How many embeddings to pull and classify per round. Matches the
    /// classifier's max batch so each round is a single prediction.
    private static let batchSize = CategoryClassifier.maxBatchSize

    // MARK: Properties

    private let store: SearchStore
    private let classifier: CategoryClassifier
    private let embedder: Embedder

    // MARK: Lifecycle

    nonisolated init(store: SearchStore, classifier: CategoryClassifier, embedder: Embedder) {
        self.store = store
        self.classifier = classifier
        self.embedder = embedder
    }

    // MARK: Functions

    /// Labels every photo that still needs a category for `modelVersion`, in
    /// batches, until the backlog drains or the task is cancelled. The caller
    /// supplies an installed classifier version; missing or unusable resources
    /// are failures so the owning coordinator can expose recovery UI.
    func classifyPending(modelVersion: Int) async throws {
        var labelled = 0
        var rounds = 0
        var outcome = "failed"
        defer {
            if outcome != "failed" {
                log.info("TileCategoryIndexer: pass \(outcome)", context: [
                    "modelVersion": "\(modelVersion)",
                    "labelled": "\(labelled)",
                    "rounds": "\(rounds)",
                ])
            }
        }
        do {
            try await classifier.prepare(modelVersion: modelVersion)

            // Built once per pass; empty when the text model is unavailable, in
            // which case the zero-shot columns are simply left nil.
            let scorer: ZeroShotScorer
            do {
                scorer = try await ZeroShotScorer.make(
                    embedder: embedder,
                    concepts: CategoryPrompts.concepts,
                )
            } catch EmbedderError.modelResourcesMissing, EmbedderError.tokenizerResourcesMissing {
                scorer = .empty
            }

            log.info("TileCategoryIndexer: pass started", context: [
                "modelVersion": "\(modelVersion)",
                "zeroShotScorerEmpty": "\(scorer.isEmpty)",
            ])
            while !Task.isCancelled {
                rounds += 1
                var stage = "candidates fetch"
                var batchSize = 0
                do {
                    let candidates = try await store.embeddingsNeedingCategory(
                        modelVersion: modelVersion,
                        limit: Self.batchSize,
                        includeMissingZeroShot: !scorer.isEmpty,
                        zeroShotRevision: CategoryPrompts.revision,
                    )
                    batchSize = candidates.count
                    guard !candidates.isEmpty else {
                        outcome = "finished"
                        return
                    }

                    stage = "classifier.classify"
                    let predictions = try await classifier.classify(
                        candidates.map(\.embedding),
                        modelVersion: modelVersion,
                    )
                    stage = "count mismatch"
                    guard predictions.count == candidates.count else {
                        throw SearchError.embeddingUnavailable
                    }
                    let zeroShotScores = scorer.scoreBatch(candidates.map(\.embedding))
                    let assignments = candidates.indices.map { index -> SearchStore.CategoryAssignment in
                        let prediction = predictions[index]
                        let zeroShot = zeroShotScores[index]
                        return SearchStore.CategoryAssignment(
                            id: candidates[index].id,
                            category: prediction.category,
                            confidence: prediction.confidence,
                            margin: prediction.margin,
                            zeroShotCategory: zeroShot?.category,
                            zeroShotTopScore: zeroShot?.topScore,
                            zeroShotMargin: zeroShot?.margin,
                        )
                    }
                    stage = "upsert"
                    try await store.upsertCategories(
                        assignments,
                        modelVersion: modelVersion,
                        zeroShotRevision: CategoryPrompts.revision,
                    )
                    labelled += candidates.count

                    // A short round means the backlog is drained.
                    if candidates.count < Self.batchSize {
                        outcome = "finished"
                        return
                    }
                } catch {
                    if !(error is CancellationError) {
                        log.error("TileCategoryIndexer: round failed", error: error, context: [
                            "stage": stage,
                            "batchSize": "\(batchSize)",
                            "labelled": "\(labelled)",
                            "round": "\(rounds)",
                        ])
                    }
                    throw error
                }
            }
            outcome = "cancelled"
        } catch {
            if error is CancellationError {
                outcome = "cancelled"
            }
            throw error
        }
    }
}
