import Accelerate
import Foundation

// MARK: - ZeroShotScorer

/// Scores photo image embeddings against SigLIP text-prompt prototypes as a
/// second, contrastive opinion next to the classifier head. Scoring is one
/// `vDSP_mmul` (all photos × all prototypes). Comparison is relative (top vs
/// runner-up), which sidesteps SigLIP's need for absolute logit calibration;
/// auto-album matching additionally gates on an absolute floor calibrated from
/// member self-scores.
struct ZeroShotScorer: Sendable {

    struct Score: Sendable {
        /// How clearly the top category beats the next best.
        var margin: Float {
            topScore - runnerUpScore
        }

        let category: String
        let topScore: Float
        let runnerUpScore: Float
    }

    static var empty: ZeroShotScorer {
        ZeroShotScorer(concepts: [], prototypes: [], dimension: 0)
    }

    var isEmpty: Bool {
        concepts.isEmpty
    }

    private let concepts: [Concept]
    /// Aligned with `concepts`; each L2-normalized, dimension `dimension`.
    private let prototypes: [Float]
    /// `dimension × concepts` layout, the right operand for `vDSP_mmul`.
    private let transposedPrototypes: [Float]
    private let dimension: Int

    init(concepts: [Concept], prototypes: [Float], dimension: Int) {
        self.concepts = concepts
        self.prototypes = prototypes
        self.dimension = dimension

        var transposed = [Float](repeating: 0, count: prototypes.count)
        for concept in concepts.indices {
            for component in 0..<dimension {
                transposed[component * concepts.count + concept] = prototypes[concept * dimension + component]
            }
        }
        transposedPrototypes = transposed
    }

    /// Scores a batch of L2-normalized embeddings, one `Score?` per input.
    func scoreBatch(_ embeddings: [[Float]]) -> [Score?] {
        let count = embeddings.count
        guard count > 0, !concepts.isEmpty, dimension > 0 else {
            return Array(repeating: nil, count: count)
        }
        let conceptCount = concepts.count

        var matrix = [Float](repeating: 0, count: count * dimension)
        for (row, embedding) in embeddings.enumerated() where embedding.count == dimension {
            matrix.withUnsafeMutableBufferPointer { buffer in
                embedding.withUnsafeBufferPointer { source in
                    buffer.baseAddress!.advanced(by: row * dimension)
                        .update(from: source.baseAddress!, count: dimension)
                }
            }
        }

        // scores[row * conceptCount + concept] = cosine(row, concept prototype)
        var scores = [Float](repeating: 0, count: count * conceptCount)
        matrix.withUnsafeBufferPointer { matrixBuffer in
            transposedPrototypes.withUnsafeBufferPointer { prototypeBuffer in
                scores.withUnsafeMutableBufferPointer { scoreBuffer in
                    vDSP_mmul(
                        matrixBuffer.baseAddress!,
                        1,
                        prototypeBuffer.baseAddress!,
                        1,
                        scoreBuffer.baseAddress!,
                        1,
                        vDSP_Length(count),
                        vDSP_Length(conceptCount),
                        vDSP_Length(dimension),
                    )
                }
            }
        }

        var results = [Score?](repeating: nil, count: count)
        for row in 0..<count {
            var topIndex = -1
            var top = -Float.greatestFiniteMagnitude
            var runnerUp = -Float.greatestFiniteMagnitude
            for concept in 0..<conceptCount {
                let value = scores[row * conceptCount + concept]
                if value > top {
                    runnerUp = top
                    top = value
                    topIndex = concept
                } else if value > runnerUp {
                    runnerUp = value
                }
            }
            guard topIndex >= 0 else {
                continue
            }
            results[row] = Score(
                category: concepts[topIndex].category,
                topScore: top,
                runnerUpScore: max(runnerUp, 0),
            )
        }
        return results
    }
}

// MARK: - Building prototypes

extension ZeroShotScorer {

    /// Embeds each concept's prompts with the text encoder and averages them
    /// into one L2-normalized prototype. Concepts whose prompts produce no
    /// usable embedding are skipped.
    @EmbeddingActor
    static func make(embedder: Embedder, concepts: [Concept]) async throws -> ZeroShotScorer {
        // `embed(text:)` requires the text model to be loaded; it does not load
        // on demand. Load it up front so prompt embedding does not throw.
        try await embedder.loadTextModel()

        var kept = [Concept]()
        var flattened = [Float]()
        var dimension = 0

        for concept in concepts {
            guard let prototype = try await prototype(for: concept.prompts, embedder: embedder) else {
                continue
            }
            if dimension == 0 {
                dimension = prototype.count
            }
            guard prototype.count == dimension else {
                continue
            }
            kept.append(concept)
            flattened.append(contentsOf: prototype)
        }

        return ZeroShotScorer(concepts: kept, prototypes: flattened, dimension: dimension)
    }

    @EmbeddingActor
    static func prototype(for prompts: [String], embedder: Embedder) async throws -> [Float]? {
        var sum = [Float]()
        var count = 0
        for prompt in prompts {
            guard let embedding = try await embedder.embed(text: prompt).first, !embedding.isEmpty else {
                continue
            }
            if sum.isEmpty {
                sum = embedding
            } else if sum.count == embedding.count {
                for index in sum.indices {
                    sum[index] += embedding[index]
                }
            }
            count += 1
        }
        guard count > 0, !sum.isEmpty else {
            return nil
        }
        let inverse = 1 / Float(count)
        for index in sum.indices {
            sum[index] *= inverse
        }
        return VectorCodec.normalized(sum)
    }
}
