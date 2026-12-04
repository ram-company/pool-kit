import Accelerate
import Foundation

// MARK: - VectorStorage

/// Immutable backing storage for one snapshot of the normalized vector matrix: the ids and the half-float chunks of
/// rows (`VectorMatrixCache.chunkRows` rows each), shared with the live cache until it mutates a chunk.
final class VectorStorage: Sendable {

    // MARK: Properties

    let ids: [String]
    let chunks: [[Float16]]
    let dimension: Int
    let chunkRows: Int

    // MARK: Lifecycle

    init(ids: [String], chunks: [[Float16]], dimension: Int, chunkRows: Int) {
        self.ids = ids
        self.chunks = chunks
        self.dimension = dimension
        self.chunkRows = chunkRows
    }

}

// MARK: - VectorMatrixSnapshot

struct VectorMatrixSnapshot: Sendable {

    // MARK: Computed Properties

    var ids: [String] {
        storage.ids
    }

    var dimension: Int {
        storage.dimension
    }

    // MARK: Properties

    private let storage: VectorStorage

    // MARK: Lifecycle

    init(storage: VectorStorage) {
        self.storage = storage
    }

    // MARK: Functions

    /// Scores every row against the query one chunk at a time: the chunk is widened to single precision into one
    /// scratch block (3 MB at 1,024 rows of 768) and multiplied there.
    func search(queryEmbedding: [Float],
                topK: Int,
                excluding excluded: Set<String> = []) throws -> [(id: String, score: Float)] {
        let ids = storage.ids
        let dimension = storage.dimension
        guard topK > 0, !ids.isEmpty, queryEmbedding.count == dimension else {
            return []
        }
        let query = VectorCodec.normalized(queryEmbedding)
        guard !query.isEmpty else {
            return []
        }

        let resultLimit = min(topK, ids.count)
        let blockRows = min(storage.chunkRows, ids.count)
        var block = [Float](repeating: 0, count: blockRows * dimension)
        var scores = [Float](repeating: 0, count: blockRows)
        var topResults = TopKBuffer<(id: String, score: Float)>(
            limit: resultLimit,
            score: \.score,
        )

        var rowStart = 0
        for chunk in storage.chunks {
            try Task.checkCancellation()
            let rows = chunk.count / dimension
            guard rows > 0 else {
                continue
            }
            chunk.withUnsafeBufferPointer { chunkBuffer in
                block.withUnsafeMutableBufferPointer { blockBuffer in
                    HalfFloatConversion.widen(chunkBuffer, into: blockBuffer)
                }
            }
            block.withUnsafeBufferPointer { blockBuffer in
                query.withUnsafeBufferPointer { queryBuffer in
                    scores.withUnsafeMutableBufferPointer { scoreBuffer in
                        guard let blockBase = blockBuffer.baseAddress,
                              let queryBase = queryBuffer.baseAddress,
                              let scoreBase = scoreBuffer.baseAddress else {
                            return
                        }
                        vDSP_mmul(
                            blockBase,
                            1,
                            queryBase,
                            1,
                            scoreBase,
                            1,
                            vDSP_Length(rows),
                            1,
                            vDSP_Length(dimension),
                        )
                    }
                }
            }
            for localRow in 0..<rows {
                let id = ids[rowStart + localRow]
                guard !excluded.contains(id) else {
                    continue
                }
                topResults.insert((
                    id: id,
                    score: scores[localRow],
                ))
            }
            rowStart += rows
        }

        return topResults.elements
    }
}
