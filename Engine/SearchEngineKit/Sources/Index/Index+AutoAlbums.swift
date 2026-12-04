import Accelerate
import Foundation

// MARK: - Auto-album matching

extension Index {

    private static let albumConceptName = "album"
    private static let otherConceptName = "Other"
    private static let candidateBatchSize = 2048

    /// Replays one pulse after the store observer is installed, then pings
    /// after every category-label write. Consumers recompute derived groupings
    /// (suggestions, category-fed albums) on each pulse.
    public nonisolated var categoryUpdates: AsyncStream<Void> {
        let index = self
        let store = store
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task(priority: .utility) {
                do {
                    try await index.prepare()
                } catch {
                    log.error("Index: category updates prepare failed", context: ["error": String(describing: error)])
                    continuation.finish()
                    return
                }
                let updates = await store.categoryUpdates()
                for await _ in updates {
                    guard !Task.isCancelled else {
                        break
                    }
                    continuation.yield(())
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func pendingCategoryCount(modelVersion: Int) async throws -> Int {
        try await prepare()
        return try await store.pendingCategoryCount(modelVersion: modelVersion)
    }

    /// Scores current-corpus embeddings against the album's blended prototype
    /// (description text prompts — name only as the legacy fallback — plus the
    /// manual-member centroid once enough examples exist) and returns the
    /// candidates that clear the gates, best-first. Scans incrementally from
    /// `query.indexedAfter`.
    public func autoAlbumMatches(_ query: AutoAlbumQuery) async throws -> AutoAlbumMatchResult {
        try await prepare()
        let options = query.options

        try await embedder.loadTextModel()
        guard let textPrototype = try await ZeroShotScorer.prototype(
            for: AutoAlbumPrompts.prompts(name: query.name, description: query.description),
            embedder: embedder,
        ) else {
            throw SearchError.embeddingUnavailable
        }
        guard let otherConcept = CategoryPrompts.concepts.first(where: { $0.category == Self.otherConceptName }),
              let otherPrototype = try await ZeroShotScorer.prototype(for: otherConcept.prompts, embedder: embedder),
              otherPrototype.count == textPrototype.count else {
            throw SearchError.embeddingUnavailable
        }

        let recentMembers = Array(query.prototypeLocalIdentifiers.prefix(options.maximumCentroidMembers))
        let memberEmbeddings = try await store.embeddings(forLocalIdentifiers: recentMembers)
            .map(\.embedding)
            .filter { $0.count == textPrototype.count }

        var prototype = textPrototype
        if memberEmbeddings.count >= options.minimumMemberEmbeddings,
           let centroid = VectorCodec.normalizedCentroid(of: memberEmbeddings) {
            prototype = Self.blended(
                text: textPrototype,
                centroid: centroid,
                textWeight: options.textPrototypeWeight,
            )
        }

        let scorer = ZeroShotScorer(
            concepts: [
                Concept(category: Self.albumConceptName, prompts: []),
                Concept(category: Self.otherConceptName, prompts: []),
            ],
            prototypes: prototype + otherPrototype,
            dimension: prototype.count,
        )

        var threshold = options.absoluteScoreFloor
        if memberEmbeddings.count >= options.minimumMemberEmbeddings {
            let selfScores = memberEmbeddings.map { VectorCodec.dot($0, prototype) }
            if let calibrated = Self.quantile(of: selfScores, options.calibrationQuantile) {
                threshold = max(threshold, calibrated)
            }
        }

        let skippedIdentifiers = Set(query.memberLocalIdentifiers).union(query.excludedLocalIdentifiers)
        var matches = [AutoAlbumMatch]()
        var scoredThrough: Date?
        var scoredCount = 0
        var cursor: SearchStore.AutoAlbumCandidateCursor?

        while true {
            try Task.checkCancellation()
            let candidates = try await store.autoAlbumCandidates(
                indexedAfter: query.indexedAfter,
                after: cursor,
                limit: Self.candidateBatchSize,
            )
            guard let lastCandidate = candidates.last else {
                break
            }
            cursor = SearchStore.AutoAlbumCandidateCursor(updatedAt: lastCandidate.updatedAt, id: lastCandidate.id)
            scoredThrough = max(scoredThrough ?? .distantPast, lastCandidate.updatedAt)

            let eligible = candidates.filter {
                !skippedIdentifiers.contains($0.id) && query.candidateFilter?($0.id) != false
            }
            scoredCount += eligible.count
            if !eligible.isEmpty {
                let scores = scorer.scoreBatch(eligible.map(\.embedding))
                for (candidate, score) in zip(eligible, scores) {
                    guard let score,
                          score.category == Self.albumConceptName,
                          score.margin >= options.contrastMargin,
                          score.topScore >= threshold else {
                        continue
                    }
                    matches.append(AutoAlbumMatch(localIdentifier: candidate.id, score: score.topScore))
                }
            }

            if candidates.count < Self.candidateBatchSize {
                break
            }
        }

        return AutoAlbumMatchResult.finalized(
            matches: matches,
            maximumMatches: options.maximumMatches,
            startingWatermark: query.indexedAfter,
            scannedThrough: scoredThrough,
            corpusSignature: corpusSignature,
            scoredCount: scoredCount,
        )
    }

    private static func blended(text: [Float], centroid: [Float], textWeight: Float) -> [Float] {
        var blended = [Float](repeating: 0, count: text.count)
        vDSP.multiply(textWeight, text, result: &blended)
        var weightedCentroid = [Float](repeating: 0, count: centroid.count)
        vDSP.multiply(1 - textWeight, centroid, result: &weightedCentroid)
        vDSP.add(blended, weightedCentroid, result: &blended)
        return VectorCodec.normalized(blended)
    }

    private static func quantile(of values: [Float], _ quantile: Float) -> Float? {
        guard !values.isEmpty else {
            return nil
        }
        let sorted = values.sorted()
        let position = Float(sorted.count - 1) * min(max(quantile, 0), 1)
        let lowerIndex = Int(position.rounded(.down))
        let upperIndex = Int(position.rounded(.up))
        guard lowerIndex != upperIndex else {
            return sorted[lowerIndex]
        }
        let fraction = position - Float(lowerIndex)
        return sorted[lowerIndex] * (1 - fraction) + sorted[upperIndex] * fraction
    }
}
