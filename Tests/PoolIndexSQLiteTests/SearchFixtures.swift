import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolSearchScan
@_spi(PoolCLI) import PoolSearchTesting
import PoolSources

/// A text backend with the index's error type: each text's vector as given, and no image encoder.
struct TextVectors: EmbeddingBackend {
    let vectors: [String: [Float]]
    var imageSide: CGFloat { 224 }

    func imageEncoder(_ units: ComputeUnits) async throws(IndexError) -> any ImageEncoding<IndexError> { throw .io("no image encoder") }

    func embed(text: String) async throws(IndexError) -> [Float] {
        guard let vector = vectors[text] else { throw .io("no vector for \(text)") }
        return vector
    }
}

/// The same numbers for the same seed on every run (SplitMix64).
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unitVector(dimension: Int) -> [Float] {
        Search<IndexError>.normalized((0..<dimension).map { _ in Float.random(in: -1...1, using: &self) })
    }
}

extension PhotoStore {
    /// A search over this store with nobody named, where each text has the vector given.
    func search(texts: [String: [Float]]) -> Search<IndexError> {
        Search(
            index: self, people: FixedPeopleLookup<IndexError>([:]) { .io("nobody is called \($0)") }, model: .siglip2,
            backend: TextVectors(vectors: texts), isIndexing: { false })
    }

    /// Gives every pending photo a seeded random vector, 1,000 a commit.
    func embedPending(dimension: Int, using generator: inout SeededGenerator) throws {
        var cursor: PendingCursor?
        while true {
            let pending = try pendingEmbeddings(after: cursor, limit: 1_000)
            guard let last = pending.last else { return }
            cursor = last.cursor
            var vectors = [(rowID: Int64, vector: [Float])]()
            for photo in pending { vectors.append((photo.rowID, generator.unitVector(dimension: dimension))) }
            try saveEmbeddings(vectors, failures: [])
        }
    }
}
