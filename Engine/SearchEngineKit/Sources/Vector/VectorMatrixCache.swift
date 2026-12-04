import Foundation

// MARK: - VectorMatrixCache

/// The live, mutable home of every indexed asset's normalized vector.
///
/// Vectors are held as half floats in fixed-size chunks of rows. Half precision halves the matrix (1.5 KB per
/// 768-dimension vector instead of 3 KB; cosine scores move by about 1e-3), and the chunks bound copy-on-write: a
/// snapshot shares every chunk, and a mutation while a search still holds one copies only the chunk it touches
/// (1.5 MB) instead of the whole matrix. `snapshot()` is therefore cheap at any time.
struct VectorMatrixCache {

    // MARK: Static Properties

    static let chunkRows = 1_024

    // MARK: Computed Properties

    var count: Int {
        ids.count
    }

    /// The matrix's allocated bytes, capacity included.
    var vectorByteCount: Int {
        chunks.reduce(0) { $0 + $1.capacity } * MemoryLayout<Float16>.stride
    }

    // MARK: Properties

    private var ids = [String]()
    private var chunks = [[Float16]]()
    private var indicesByID = [String: Int]()
    private var dimension = 0

    // MARK: Functions

    func snapshot() -> VectorMatrixSnapshot {
        VectorMatrixSnapshot(storage: VectorStorage(
            ids: ids,
            chunks: chunks,
            dimension: dimension,
            chunkRows: Self.chunkRows,
        ))
    }

    mutating func rebuild(from rows: [SearchEmbeddingRow]) {
        self = VectorMatrixCache()
        reserveCapacity(rows: rows.count)
        for row in rows {
            appendStored(id: row.id, data: row.vector, dimension: row.dimension)
        }
    }

    mutating func reserveCapacity(rows: Int) {
        ids.reserveCapacity(rows)
        indicesByID.reserveCapacity(rows)
        chunks.reserveCapacity((rows + Self.chunkRows - 1) / Self.chunkRows)
    }

    /// Appends one stored row, decoding its blob straight into the matrix. A row whose dimension disagrees with the
    /// first one's is skipped, as is one whose blob is not that many floats.
    mutating func appendStored(id: String, data: Data, dimension rowDimension: Int) {
        guard rowDimension > 0, indicesByID[id] == nil else {
            return
        }
        if dimension == 0 {
            dimension = rowDimension
        }
        guard rowDimension == dimension, data.count == dimension * MemoryLayout<Float>.stride else {
            return
        }
        data.withUnsafeBytes { rawBuffer in
            appendRow(id: id, values: rawBuffer.bindMemory(to: Float.self))
        }
    }

    mutating func upsertBatch(_ entries: [(id: String, vector: [Float])]) {
        for entry in entries {
            upsertOne(id: entry.id, vector: entry.vector)
        }
    }

    mutating func remove(id: String) {
        removeOne(id: id)
    }

    mutating func removeBatch(ids idsToRemove: [String]) {
        for id in idsToRemove {
            removeOne(id: id)
        }
    }

    func vector(id: String) -> [Float]? {
        guard let index = indicesByID[id], dimension > 0 else {
            return nil
        }
        let chunk = chunks[index / Self.chunkRows]
        let start = (index % Self.chunkRows) * dimension
        return chunk[start..<(start + dimension)].map { Float($0) }
    }

    // MARK: Private

    private mutating func appendRow(id: String, values: UnsafeBufferPointer<Float>) {
        if chunks.last.map({ $0.count >= Self.chunkRows * dimension }) ?? true {
            var chunk = [Float16]()
            chunk.reserveCapacity(Self.chunkRows * dimension)
            chunks.append(chunk)
        }
        let last = chunks.count - 1
        chunks[last].append(contentsOf: values.lazy.map { Float16($0) })
        indicesByID[id] = ids.count
        ids.append(id)
    }

    private mutating func upsertOne(id: String, vector: [Float]) {
        if dimension == 0 {
            dimension = vector.count
        }
        guard vector.count == dimension else {
            removeOne(id: id)
            return
        }

        if let index = indicesByID[id] {
            let start = (index % Self.chunkRows) * dimension
            chunks[index / Self.chunkRows].replaceSubrange(
                start..<(start + dimension),
                with: vector.lazy.map { Float16($0) },
            )
        } else {
            vector.withUnsafeBufferPointer { appendRow(id: id, values: $0) }
        }
    }

    private mutating func removeOne(id: String) {
        guard let index = indicesByID.removeValue(forKey: id) else {
            return
        }

        let lastIndex = ids.count - 1
        let lastChunk = lastIndex / Self.chunkRows
        if index != lastIndex {
            let lastID = ids[lastIndex]
            ids[index] = lastID
            indicesByID[lastID] = index

            let sourceStart = (lastIndex % Self.chunkRows) * dimension
            let moved = Array(chunks[lastChunk][sourceStart..<(sourceStart + dimension)])
            let targetStart = (index % Self.chunkRows) * dimension
            chunks[index / Self.chunkRows].replaceSubrange(targetStart..<(targetStart + dimension), with: moved)
        }

        ids.removeLast()
        chunks[lastChunk].removeLast(dimension)
        if chunks[lastChunk].isEmpty {
            chunks.removeLast()
        }
        if ids.isEmpty {
            dimension = 0
        }
    }
}
