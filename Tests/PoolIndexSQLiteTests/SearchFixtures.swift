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
    /// A search over this store with nobody named, where each text has the vector given. With `readingRows` it
    /// reads every row, as an index with no block of vectors does.
    func search(texts: [String: [Float]], readingRows: Bool = false) -> Search<IndexError> {
        Search(
            index: readingRows ? RowsOnly(store: self) : self, people: FixedPeopleLookup<IndexError>([:]) { .io("nobody is called \($0)") }, model: .siglip2,
            backend: TextVectors(vectors: texts), isIndexing: { false })
    }

    /// Gives every pending photo a seeded random vector, 1,000 a commit, and says how long the commits took.
    @discardableResult
    func embedPending(dimension: Int, using generator: inout SeededGenerator) throws -> Duration {
        var cursor: PendingCursor?, saving = Duration.zero
        while true {
            let pending = try pendingEmbeddings(after: cursor, limit: 1_000)
            guard let last = pending.last else { return saving }
            cursor = last.cursor
            var vectors = [(rowID: Int64, vector: [Float])]()
            for photo in pending { vectors.append((photo.rowID, generator.unitVector(dimension: dimension))) }
            saving += try ContinuousClock().measure { try saveEmbeddings(vectors, failures: []) }
        }
    }
}

/// A store as an index that keeps no block of vectors: every search over it reads the rows.
struct RowsOnly: SearchIndex {
    let store: PhotoStore

    func settled(_ query: PhotoQuery) throws(IndexError) -> PhotoQuery { try store.settled(query) }
    func progress() throws(IndexError) -> IndexProgress { try store.progress() }
    func vector(for id: String) throws(IndexError) -> [Float]? { try store.vector(for: id) }
    func records(ids: [String]) throws(IndexError) -> [PhotoRecord] { try store.records(ids: ids) }
    func wordRanks(for texts: [String], limit: Int) throws(IndexError) -> [String: Int] { try store.wordRanks(for: texts, limit: limit) }
    func withWords(among ids: [String]) throws(IndexError) -> Set<String> { try store.withWords(among: ids) }
    func wordsFound(of texts: [String], in ids: [String]) throws(IndexError) -> [String: [String]] { try store.wordsFound(of: texts, in: ids) }
    func categories(of ids: [String]) throws(IndexError) -> [String: String] { try store.categories(of: ids) }
    func holdsReadText() throws(IndexError) -> Bool { try store.holdsReadText() }
    func text(of id: String) throws(IndexError) -> String? { try store.text(of: id) }
    func filterCoverage(for query: PhotoQuery) throws(IndexError) -> [FilterCoverage] { try store.filterCoverage(for: query) }
    func scanFrames(_ visit: (String, Double, UnsafeBufferPointer<Float16>) throws -> Void) throws(IndexError) { try store.scanFrames(visit) }

    func scanVectors(_ query: PhotoQuery, _ visit: (_ id: String, _ location: Coordinate?, _ vector: UnsafeBufferPointer<Float16>) throws -> Void) throws(IndexError) {
        try store.scanVectors(query, visit)
    }

    func scan(_ query: PhotoQuery, withVectors: Bool, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>?) throws -> Void) throws(IndexError) {
        try store.scan(query, withVectors: withVectors, visit)
    }

    func scanOldestFirst(_ query: PhotoQuery, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>) throws -> Void) throws(IndexError) {
        try store.scanOldestFirst(query, visit)
    }
}
