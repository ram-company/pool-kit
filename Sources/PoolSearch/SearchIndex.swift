import Foundation
public import PoolSources

/// What search reads from an index: the photos that pass a query's filters with their vectors, the
/// words found in photos, and how far indexing has got. Ranking is search's own; the index only filters.
///
/// A vector handed to a visitor is the stored half-float vector, valid only inside the call.
@_spi(PoolCLI) public protocol SearchIndex<Failure>: Sendable {
    associatedtype Failure: Error

    /// The query ready to run: every place, source, album, event and category it names exists, and
    /// each place name is settled. People are a `PeopleLookup`'s to resolve.
    func settled(_ query: PhotoQuery) throws(Failure) -> PhotoQuery
    func progress() throws(Failure) -> IndexProgress
    /// The photo's vector, or nil when it has none yet.
    func vector(for id: String) throws(Failure) -> [Float]?
    /// The photos with these ids that the index holds, in the order asked.
    func records(ids: [String]) throws(Failure) -> [PhotoRecord]
    /// Photo ids whose words best match the texts, ranked from 1, at most `limit`.
    func wordRanks(for texts: [String], limit: Int) throws(Failure) -> [String: Int]
    /// Which of `ids` have words: text read from the photo, or a description.
    func withWords(among ids: [String]) throws(Failure) -> Set<String>
    /// Of the texts' words that the ranking by words counts, the ones the text read from each of `ids`
    /// holds, in the order asked. A photo that holds none is left out.
    func wordsFound(of texts: [String], in ids: [String]) throws(Failure) -> [String: [String]]
    /// The auto album of each of `ids` that is in one.
    func categories(of ids: [String]) throws(Failure) -> [String: String]
    /// Whether text was read from any photo: from then on a plain text search ranks by words too.
    func holdsReadText() throws(Failure) -> Bool
    /// The text read from the photo: nil while its text is unread or the index does not hold it, empty when it shows none.
    func text(of id: String) throws(Failure) -> String?
    /// Every indexed video frame: the video's id, the frame's time and its vector.
    func scanFrames(_ visit: (String, Double, UnsafeBufferPointer<Float16>) throws -> Void) throws(Failure)
    /// The id, location and vector of each photo that passes the filters and has a vector.
    func scanVectors(_ query: PhotoQuery, _ visit: (_ id: String, _ location: Coordinate?, _ vector: UnsafeBufferPointer<Float16>) throws -> Void) throws(Failure)
    /// Runs `body` with every vector as one block and the photos that pass the filters, for an index that keeps its
    /// vectors side by side; nil when it does not, and `scanVectors` reads them.
    func withVectorBlock<Result>(_ query: PhotoQuery, _ body: (VectorBlock) throws -> Result) throws(Failure) -> Result?
    /// Each photo that passes the filters. With `withVectors`, only photos that have a vector, each with it.
    func scan(_ query: PhotoQuery, withVectors: Bool, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>?) throws -> Void) throws(Failure)
    /// Each photo that passes the filters and has a date and a vector, with it, oldest first (ties by the order the
    /// index holds them in).
    func scanOldestFirst(_ query: PhotoQuery, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>) throws -> Void) throws(Failure)
    /// For each filter that reads what an opt-in job writes, how far that job has got among the
    /// photos the other filters leave, counted by the region's box.
    func filterCoverage(for query: PhotoQuery) throws(Failure) -> [FilterCoverage]
    /// Where and when each located photo that passes the filters was taken, newest first and undated ones last,
    /// photos of one moment in no set order, with or without a vector. Only the box of a region is tested: the caller
    /// checks the region itself.
    func locations(_ query: PhotoQuery) throws(Failure) -> [PhotoLocation]
}

@_spi(PoolCLI) extension SearchIndex {
    public func withVectorBlock<Result>(_ query: PhotoQuery, _ body: (VectorBlock) throws -> Result) throws(Failure) -> Result? { nil }

    /// An index with no shorter way reads whole photos.
    public func locations(_ query: PhotoQuery) throws(Failure) -> [PhotoLocation] {
        var located = [PhotoLocation]()
        try scan(query, withVectors: false) { record, _ in
            if let coordinate = record.location { located.append(PhotoLocation(id: record.id, source: record.source, coordinate: coordinate, date: record.creationDate)) }
        }
        return located.sorted { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
    }
}
