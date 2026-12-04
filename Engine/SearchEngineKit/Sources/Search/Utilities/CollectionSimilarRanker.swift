import Foundation

// MARK: - CollectionSimilarRanker

enum CollectionSimilarRanker {

    // MARK: Types

    struct CandidateSearchScores: Sendable {
        var reciprocalRankScore: Float
        var sourceHitCount: Int
    }

    private struct ScoredResult: Sendable {
        let result: SearchResult
        let rerankScore: Float
        let supportCount: Int
        let sourceHitCount: Int
        let reciprocalRankScore: Float
        let passesCollectionFilter: Bool
    }

    // MARK: Static Properties

    static let candidateAbsoluteMinimumScore: Float = 0.77
    static let candidateRelativeToBestScore: Float = 0.77

    static let filteredResultMinimumCount = 40

    private static let reciprocalRankConstant: Float = 60
    private static let topAverageCount = 3
    private static let strictFilteringSourceCount = 4
    private static let minimumSupportCount = 2
    private static let supportMinimumScore: Float = 0.72
    private static let topAverageMinimumScore: Float = 0.8
    private static let topAverageRelativeToBestScore: Float = 0.88
    private static let topAverageWeight: Float = 0.72
    private static let bestScoreWeight: Float = 0.18
    private static let supportWeight: Float = 0.06
    private static let reciprocalRankWeight: Float = 1

    // MARK: Static Functions

    static func rankContribution(forRank rank: Int) -> Float {
        1 / (reciprocalRankConstant + Float(rank + 1))
    }

    static func rankedResults(candidateEmbeddings: [(localIdentifier: String, embedding: [Float])],
                              candidatesByID: [String: CandidateSearchScores],
                              sourceEmbeddings: [[Float]],
                              limit: Int) -> [SearchResult] {
        var scored = candidateEmbeddings.compactMap { candidate -> ScoredResult? in
            guard let searchScores = candidatesByID[candidate.localIdentifier],
                  let metrics = similarityMetrics(
                      candidateEmbedding: candidate.embedding,
                      sourceEmbeddings: sourceEmbeddings,
                  ) else {
                return nil
            }

            let rerankScore = collectionRerankScore(
                bestScore: metrics.bestScore,
                topAverageScore: metrics.topAverageScore,
                supportCount: metrics.supportCount,
                sourceCount: sourceEmbeddings.count,
                reciprocalRankScore: searchScores.reciprocalRankScore,
            )
            return ScoredResult(
                result: SearchResult(id: candidate.localIdentifier, score: metrics.topAverageScore),
                rerankScore: rerankScore,
                supportCount: metrics.supportCount,
                sourceHitCount: searchScores.sourceHitCount,
                reciprocalRankScore: searchScores.reciprocalRankScore,
                passesCollectionFilter: passesCollectionSimilarityFilter(
                    bestScore: metrics.bestScore,
                    topAverageScore: metrics.topAverageScore,
                    supportCount: metrics.supportCount,
                    sourceCount: sourceEmbeddings.count,
                ),
            )
        }

        let filtered = scored.filter(\.passesCollectionFilter)
        if filtered.count >= min(limit, filteredResultMinimumCount) {
            scored = filtered
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.rerankScore != rhs.rerankScore {
                    return lhs.rerankScore > rhs.rerankScore
                }
                if lhs.supportCount != rhs.supportCount {
                    return lhs.supportCount > rhs.supportCount
                }
                if lhs.sourceHitCount != rhs.sourceHitCount {
                    return lhs.sourceHitCount > rhs.sourceHitCount
                }
                if lhs.result.score != rhs.result.score {
                    return lhs.result.score > rhs.result.score
                }
                if lhs.reciprocalRankScore != rhs.reciprocalRankScore {
                    return lhs.reciprocalRankScore > rhs.reciprocalRankScore
                }
                return lhs.result.id < rhs.result.id
            }
            .prefix(limit)
            .map(\.result)
    }

    private static func similarityMetrics(candidateEmbedding: [Float],
                                          sourceEmbeddings: [[Float]]) -> (bestScore: Float,
                                                                           topAverageScore: Float,
                                                                           supportCount: Int)? {
        let similarities = sourceEmbeddings
            .map { SearchVectorMath.dot(candidateEmbedding, $0) }
            .filter { $0.isFinite }
            .sorted(by: >)
        guard let bestScore = similarities.first else {
            return nil
        }

        let topScores = similarities.prefix(topAverageCount)
        let topAverageScore = topScores.reduce(Float(0), +) / Float(topScores.count)
        let supportCount = similarities.count(where: { $0 >= supportMinimumScore })
        return (
            bestScore: bestScore,
            topAverageScore: topAverageScore,
            supportCount: supportCount,
        )
    }

    private static func passesCollectionSimilarityFilter(bestScore: Float,
                                                         topAverageScore: Float,
                                                         supportCount: Int,
                                                         sourceCount: Int) -> Bool {
        guard sourceCount >= strictFilteringSourceCount else {
            return true
        }

        let minimumTopAverageScore = max(
            topAverageMinimumScore,
            bestScore * topAverageRelativeToBestScore,
        )
        return supportCount >= minimumSupportCount
            && topAverageScore >= minimumTopAverageScore
    }

    private static func collectionRerankScore(bestScore: Float,
                                              topAverageScore: Float,
                                              supportCount: Int,
                                              sourceCount: Int,
                                              reciprocalRankScore: Float) -> Float {
        let supportRatio = Float(supportCount) / Float(max(sourceCount, 1))
        return topAverageScore * topAverageWeight
            + bestScore * bestScoreWeight
            + supportRatio * supportWeight
            + reciprocalRankScore * reciprocalRankWeight
    }
}
