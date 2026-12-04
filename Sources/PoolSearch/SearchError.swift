/// Why a search failed: what search refuses itself, or what the index, the people lookup or the
/// model threw, as `Failure`.
public enum SearchError<Failure: Error>: Error {
    case invalidQuery(QueryError)
    /// The search needs vectors, no photo has one from this model yet, and nothing is indexing; the model's id.
    case notIndexed(model: String)
    /// Indexing has not reached what the search needs: the query does not allow partial results, or
    /// the photo to search like has no vector yet.
    case indexing(IndexProgress)
    /// The photo to search like is not in the index; its id.
    case notFound(String)
    case failed(Failure)
}
