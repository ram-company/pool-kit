import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolSearch
import PoolSources

/// What the face and text jobs score each photo's stored search vector against, so the photos they must download go
/// in the order of how likely they are to hold a face or text. On a 38,521-photo library the lowest-scoring 30% held
/// 3% of the photos with faces (Desert Ant, 400 random photos) and 3% of those with 40 characters of text or more.
enum LikelyOrder {
    static let person = ["a photo of a person", "a photo of people"]
    static let text = ["a photo with text", "a document with text", "a screenshot of an app", "a sign with words"]
}

extension PhotoIndex {
    /// Each photo `scope` leaves in, by id, scored once from its stored vector: the highest cosine against `prompts`.
    /// Nil when the index holds no vector (an app that only reads faces) or the search model cannot embed text, so the
    /// jobs keep their newest-first order and the model is never loaded for this.
    func likelyScores(_ store: OpenedIndex, scope: PhotoQuery, prompts: [String]) async -> [String: Float]? {
        guard ((try? store.progress())?.embedded ?? 0) > 0, let backend = try? model() else { return nil }
        let start = ContinuousClock.now
        var queries = [[Float]]()
        for prompt in prompts {
            guard let vector = try? await backend.embed(text: prompt) else { return nil }
            queries.append(vector)
        }
        var scores = [String: Float]()
        do throws(IndexError) {
            try store.scanVectors(scope) { id, _, vector in
                var best = -Float.infinity
                for query in queries where query.count == vector.count {
                    var dot: Float = 0
                    for index in 0..<vector.count { dot += Float(vector[index]) * query[index] }
                    best = max(best, dot)
                }
                if best > -.infinity { scores[id] = best }
            }
        } catch {
            return nil
        }
        IndexingSignposts.likelyScored(scores.count, in: ContinuousClock.now - start)
        return scores
    }
}
