import Foundation
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolSearchScan
import PoolSources
import Synchronization

/// What the face and text jobs score each photo's stored search vector against, so the photos they must download go
/// in the order of how likely they are to hold a face or text. On a 38,521-photo library the lowest-scoring 30% held
/// 3% of the photos with faces (one face model, 400 random photos) and 3% of those with 40 characters of text or more.
enum LikelyOrder {
    static let person = ["a photo of a person", "a photo of people"]
    static let text = ["a photo with text", "a document with text", "a screenshot of an app", "a sign with words"]
    /// Each prompt's vector by model signature and prompt, for the process: a few kilobytes.
    static let vectors = Mutex<[String: [Float]]>([:])
}

extension PhotoIndex {
    /// The photos among `candidates` scored from their stored vectors: each one's highest cosine against `prompts`.
    /// Nil when the index holds no vector (an app that only reads faces) or the search model cannot embed text, so the
    /// jobs keep their newest-first order. The prompts are embedded once per process and model, by a text model loaded
    /// for that alone and let go at once, so a face job does not keep the search model's text encoder.
    func likelyScores(_ store: OpenedIndex, scope: PhotoQuery, candidates: [PhotoRecord], prompts: [String]) async -> [String: Float]? {
        guard config.searchesText, !candidates.isEmpty, ((try? store.progress())?.embedded ?? 0) > 0 else { return nil }
        guard let queries = await promptVectors(prompts) else { return nil }
        let start = ContinuousClock.now
        let wanted = Set(candidates.map(\.id))
        var scores = [String: Float]()
        // A job asks a run of its photos at a time: only the vectors of the run's own dates are read.
        var scope = scope
        let dates = candidates.compactMap(\.creationDate)
        if dates.count == candidates.count, let oldest = dates.min(), let newest = dates.max() {
            // A second each way: a date read back from the index may differ from the stored one in its last digit.
            let (first, last) = (oldest.addingTimeInterval(-1), newest.addingTimeInterval(1))
            scope.from = max(scope.from ?? first, first)
            scope.to = min(scope.to ?? last, last)
        }
        do throws(IndexError) {
            try store.scanVectors(scope) { id, _, vector in
                guard wanted.contains(id), let best = Search<IndexError>.dots(queries, vector).max() else { return }
                scores[id] = Float(best)
            }
        } catch {
            return nil
        }
        IndexingSignposts.likelyScored(scores.count, in: ContinuousClock.now - start)
        return scores
    }

    /// `prompts` embedded by the config's model, kept for the process.
    private func promptVectors(_ prompts: [String]) async -> [[Float]]? {
        let signature = config.model.signature
        let known = LikelyOrder.vectors.withLock { cache in prompts.map { cache[signature + "|" + $0] } }
        if !known.contains(where: { $0 == nil }) { return known.compactMap(\.self) }
        // A text model of its own, let go when this returns: a cached backend would keep its encoder for the process.
        guard let backend = try? config.makeEmbedding(config.model) else { return nil }
        var vectors = [[Float]]()
        for prompt in prompts {
            guard let vector = try? await backend.embed(text: prompt) else { return nil }
            vectors.append(vector)
        }
        LikelyOrder.vectors.withLock { cache in for (prompt, vector) in zip(prompts, vectors) { cache[signature + "|" + prompt] = vector } }
        return vectors
    }
}
