import Foundation

// MARK: - SearchRepresentativeSelector

public enum SearchRepresentativeSelector {
    public static func positionalLocalIdentifiers(from localIdentifiers: [String], limit: Int) -> [String] {
        guard limit > 0 else {
            return []
        }
        let localIdentifiers = orderedUniqueNonEmpty(localIdentifiers)
        guard localIdentifiers.count > limit else {
            return localIdentifiers
        }
        guard limit > 1 else {
            return Array(localIdentifiers.prefix(1))
        }

        let lastIndex = localIdentifiers.count - 1
        var selected = [String]()
        var seen = Set<String>()
        selected.reserveCapacity(limit)

        for slot in 0..<limit {
            let index = slot * lastIndex / (limit - 1)
            let localIdentifier = localIdentifiers[index]
            if seen.insert(localIdentifier).inserted {
                selected.append(localIdentifier)
            }
        }

        if selected.count < limit {
            for localIdentifier in localIdentifiers where seen.insert(localIdentifier).inserted {
                selected.append(localIdentifier)
                if selected.count == limit {
                    break
                }
            }
        }

        return selected
    }

    static func orderedUniqueNonEmpty(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { value in
            !value.isEmpty && seen.insert(value).inserted
        }
    }

    static func semanticLocalIdentifiers(from embeddings: [(localIdentifier: String, embedding: [Float])],
                                         limit: Int) -> [String] {
        guard limit > 0, !embeddings.isEmpty else {
            return []
        }
        guard embeddings.count > limit else {
            return embeddings.map { $0.localIdentifier }
        }

        let centroid = centroidEmbedding(from: embeddings.map { $0.embedding })
        let firstIndex = closestIndex(to: centroid, in: embeddings) ?? 0
        var selectedIndices = Set([firstIndex])
        var selected = [embeddings[firstIndex].localIdentifier]
        selected.reserveCapacity(limit)

        var nearestSelectedSimilarities = embeddings.map { candidate in
            SearchVectorMath.dot(candidate.embedding, embeddings[firstIndex].embedding)
        }

        while selected.count < limit {
            guard let nextIndex = nextDiverseIndex(
                embeddings: embeddings,
                centroid: centroid,
                selectedIndices: selectedIndices,
                nearestSelectedSimilarities: nearestSelectedSimilarities,
            ) else {
                break
            }

            selectedIndices.insert(nextIndex)
            selected.append(embeddings[nextIndex].localIdentifier)
            for index in embeddings.indices where !selectedIndices.contains(index) {
                let similarity = SearchVectorMath.dot(embeddings[index].embedding, embeddings[nextIndex].embedding)
                nearestSelectedSimilarities[index] = max(nearestSelectedSimilarities[index], similarity)
            }
        }

        return selected
    }

    private static func nextDiverseIndex(embeddings: [(localIdentifier: String, embedding: [Float])],
                                         centroid: [Float],
                                         selectedIndices: Set<Int>,
                                         nearestSelectedSimilarities: [Float]) -> Int? {
        var bestIndex: Int?
        var bestNearestSimilarity = Float.infinity
        var bestCentroidSimilarity = -Float.infinity

        for index in embeddings.indices where !selectedIndices.contains(index) {
            let nearestSimilarity = nearestSelectedSimilarities[index]
            let centroidSimilarity = centroid.isEmpty ? 0 : SearchVectorMath.dot(embeddings[index].embedding, centroid)
            guard nearestSimilarity < bestNearestSimilarity
                || (nearestSimilarity == bestNearestSimilarity && centroidSimilarity > bestCentroidSimilarity) else {
                continue
            }
            bestIndex = index
            bestNearestSimilarity = nearestSimilarity
            bestCentroidSimilarity = centroidSimilarity
        }

        return bestIndex
    }

    private static func closestIndex(to vector: [Float],
                                     in embeddings: [(localIdentifier: String, embedding: [Float])]) -> Int? {
        guard !vector.isEmpty else {
            return nil
        }

        var bestIndex: Int?
        var bestSimilarity = -Float.infinity
        for index in embeddings.indices {
            let similarity = SearchVectorMath.dot(embeddings[index].embedding, vector)
            if similarity > bestSimilarity {
                bestSimilarity = similarity
                bestIndex = index
            }
        }
        return bestIndex
    }

    private static func centroidEmbedding(from embeddings: [[Float]]) -> [Float] {
        VectorCodec.normalizedCentroid(of: embeddings) ?? []
    }
}
