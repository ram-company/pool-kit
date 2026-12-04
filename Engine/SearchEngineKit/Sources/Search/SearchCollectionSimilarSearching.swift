public protocol SearchCollectionSimilarSearching: Sendable {
    func findCollectionSimilarResults(for sourceLocalIdentifiers: [String],
                                      excluding excluded: Set<String>,
                                      perSourceLimit: Int,
                                      limit: Int) async throws -> [SearchResult]
}
