import Foundation
@_spi(PoolCLI) public import PoolSearch
public import PoolSources

/// An index for tests: photos, their vectors, video frames and words, in memory. It applies none of
/// a query's filters (every photo passes) and never fails; `Failure` is whatever the search it
/// serves throws.
@_spi(PoolCLI) public struct InMemorySearchIndex<Failure: Error>: SearchIndex {
    public var photos: [PhotoRecord]
    /// Vectors by photo id; a photo without one is not embedded yet.
    public var vectors: [String: [Float]]
    public var frames: [(id: String, time: Double, vector: [Float])]
    /// Words by photo id: text read from it, or its description.
    public var words: [String: String]
    /// Auto albums by photo id.
    public var categories: [String: String]

    public init(
        photos: [PhotoRecord] = [], vectors: [String: [Float]] = [:], frames: [(id: String, time: Double, vector: [Float])] = [],
        words: [String: String] = [:], categories: [String: String] = [:],
    ) {
        self.photos = photos
        self.vectors = vectors
        self.frames = frames
        self.words = words
        self.categories = categories
    }

    public func settled(_ query: PhotoQuery) throws(Failure) -> PhotoQuery { query }

    public func progress() throws(Failure) -> IndexProgress {
        IndexProgress(
            total: photos.count, embedded: photos.count { vectors[$0.id] != nil }, failed: 0,
            located: photos.count { $0.location != nil })
    }

    public func vector(for id: String) throws(Failure) -> [Float]? { vectors[id] }

    public func records(ids: [String]) throws(Failure) -> [PhotoRecord] {
        ids.compactMap { id in photos.first { $0.id == id } }
    }

    /// Photos whose words contain any of the texts, in the order the index holds them.
    public func wordRanks(for texts: [String], limit: Int) throws(Failure) -> [String: Int] {
        let found = photos.filter { photo in
            words[photo.id].map { words in texts.contains { words.localizedCaseInsensitiveContains($0) } } ?? false
        }
        return Dictionary(uniqueKeysWithValues: found.prefix(limit).enumerated().map { ($1.id, $0 + 1) })
    }

    public func withWords(among ids: [String]) throws(Failure) -> Set<String> {
        Set(ids.filter { words[$0] != nil })
    }

    /// Every word of the texts that a photo's words contain: the fake has no rule for which words count.
    public func wordsFound(of texts: [String], in ids: [String]) throws(Failure) -> [String: [String]] {
        let asked = texts.flatMap { $0.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) }.map { $0.lowercased() }
        return Dictionary(uniqueKeysWithValues: ids.compactMap { id in
            let found = asked.filter { words[id]?.localizedCaseInsensitiveContains($0) ?? false }
            return found.isEmpty ? nil : (id, found)
        })
    }

    public func categories(of ids: [String]) throws(Failure) -> [String: String] {
        categories.filter { ids.contains($0.key) }
    }

    public func holdsReadText() throws(Failure) -> Bool { !words.isEmpty }

    public func text(of id: String) throws(Failure) -> String? { words[id] }

    /// A visitor that throws stops the test here and in the two scans below: the fake has no `Failure` to carry it.
    public func scanFrames(_ visit: (String, Double, UnsafeBufferPointer<Float16>) throws -> Void) throws(Failure) {
        Self.visiting { try frames.forEach { frame in try Self.halves(frame.vector) { try visit(frame.id, frame.time, $0) } } }
    }

    public func scanVectors(_ query: PhotoQuery, _ visit: (_ id: String, _ location: Coordinate?, _ vector: UnsafeBufferPointer<Float16>) throws -> Void) throws(Failure) {
        Self.visiting {
            try photos.forEach { photo in
                guard let vector = vectors[photo.id] else { return }
                try Self.halves(vector) { try visit(photo.id, photo.location, $0) }
            }
        }
    }

    public func scan(_ query: PhotoQuery, withVectors: Bool, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>?) throws -> Void) throws(Failure) {
        Self.visiting {
            try photos.forEach { photo in
                if let vector = vectors[photo.id] {
                    try Self.halves(vector) { try visit(photo, withVectors ? $0 : nil) }
                } else if !withVectors {
                    try visit(photo, nil)
                }
            }
        }
    }

    public func scanOldestFirst(_ query: PhotoQuery, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>) throws -> Void) throws(Failure) {
        let dated = photos.enumerated().compactMap { offset, photo in photo.creationDate.map { (date: $0, offset: offset, photo: photo) } }
        Self.visiting {
            for (_, _, photo) in dated.sorted(by: { ($0.date, $0.offset) < ($1.date, $1.offset) }) {
                guard let vector = vectors[photo.id] else { continue }
                try Self.halves(vector) { try visit(photo, $0) }
            }
        }
    }

    private static func visiting(_ scan: () throws -> Void) {
        do { try scan() } catch { preconditionFailure("a scan's visitor threw \(error)") }
    }

    public func filterCoverage(for query: PhotoQuery) throws(Failure) -> [FilterCoverage] { [] }

    private static func halves(_ vector: [Float], _ body: (UnsafeBufferPointer<Float16>) throws -> Void) rethrows {
        try vector.map(Float16.init).withUnsafeBufferPointer(body)
    }
}
