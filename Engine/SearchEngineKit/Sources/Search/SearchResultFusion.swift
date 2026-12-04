import Foundation

// MARK: - SearchResultFusion

public enum SearchResultFusion {

    // MARK: Types

    private struct RankedCandidate {
        var id: String
        var score: Double
        var bestRank: Int
        var firstAppearance: Int
        var appearedInVision: Bool
        var appearedInText: Bool
    }

    // MARK: Static Functions

    public static func searchResults(from documentResults: [SearchDocumentResult]) -> [SearchResult] {
        var seenLocalIdentifiers = Set<String>()
        var results = [SearchResult]()
        results.reserveCapacity(documentResults.count)

        for result in documentResults {
            let localIdentifier = result.document.localIdentifier
            guard seenLocalIdentifiers.insert(localIdentifier).inserted else {
                continue
            }
            results.append(SearchResult(
                id: localIdentifier,
                score: Float(result.score),
            ))
        }

        return results
    }

    public static func fuse(visionResults: [SearchResult],
                            textResults: [SearchResult],
                            limit: Int,
                            options: SearchFusionOptions = SearchFusionOptions()) -> [SearchResult] {
        guard limit > 0 else {
            return []
        }

        let visionResults = dedupedResults(visionResults)
        let textResults = dedupedResults(textResults)
        if visionResults.isEmpty {
            return Array(textResults.prefix(limit))
        }
        if textResults.isEmpty {
            return Array(visionResults.prefix(limit))
        }

        var candidates = [String: RankedCandidate](minimumCapacity: visionResults.count + textResults.count)
        for (index, result) in visionResults.enumerated() {
            let rank = index + 1
            upsert(
                result,
                rank: rank,
                firstAppearance: index,
                channelScore: options.visionWeight / (options.rrfK + Double(rank)),
                options: options,
                appearedInVision: true,
                appearedInText: false,
                candidates: &candidates,
            )
        }

        let textFirstAppearanceOffset = visionResults.count
        for (index, result) in textResults.enumerated() {
            let rank = index + 1
            upsert(
                result,
                rank: rank,
                firstAppearance: textFirstAppearanceOffset + index,
                channelScore: options.textWeight / (options.rrfK + Double(rank)),
                options: options,
                appearedInVision: false,
                appearedInText: true,
                candidates: &candidates,
            )
        }

        return candidates.values
            .map { candidate in
                var candidate = candidate
                if candidate.appearedInVision, candidate.appearedInText {
                    candidate.score += options.overlapBoost
                }
                return candidate
            }
            .sorted(by: compare)
            .prefix(limit)
            .map { SearchResult(id: $0.id, score: Float($0.score)) }
    }

    public static func fuse(visionResults: [SearchResult],
                            documentResults: [SearchDocumentResult],
                            limit: Int,
                            options: SearchFusionOptions = SearchFusionOptions()) -> [SearchResult] {
        fuse(
            visionResults: visionResults,
            textResults: searchResults(from: documentResults),
            limit: limit,
            options: options,
        )
    }

    private static func dedupedResults(_ results: [SearchResult]) -> [SearchResult] {
        var seenIdentifiers = Set<String>()
        return results.filter { seenIdentifiers.insert($0.id).inserted }
    }

    private static func upsert(_ result: SearchResult,
                               rank: Int,
                               firstAppearance: Int,
                               channelScore: Double,
                               options: SearchFusionOptions,
                               appearedInVision: Bool,
                               appearedInText: Bool,
                               candidates: inout [String: RankedCandidate]) {
        let rawScore = options.rawScoreWeight * Double(Swift.max(result.score, 0))
        if var candidate = candidates[result.id] {
            candidate.score += channelScore + rawScore
            candidate.bestRank = min(candidate.bestRank, rank)
            candidate.firstAppearance = min(candidate.firstAppearance, firstAppearance)
            candidate.appearedInVision = candidate.appearedInVision || appearedInVision
            candidate.appearedInText = candidate.appearedInText || appearedInText
            candidates[result.id] = candidate
            return
        }

        candidates[result.id] = RankedCandidate(
            id: result.id,
            score: channelScore + rawScore,
            bestRank: rank,
            firstAppearance: firstAppearance,
            appearedInVision: appearedInVision,
            appearedInText: appearedInText,
        )
    }

    private static func compare(_ lhs: RankedCandidate, _ rhs: RankedCandidate) -> Bool {
        if lhs.score != rhs.score {
            return lhs.score > rhs.score
        }
        if lhs.bestRank != rhs.bestRank {
            return lhs.bestRank < rhs.bestRank
        }
        return lhs.firstAppearance < rhs.firstAppearance
    }
}
