// MARK: - SearchExecutor + Find Similar

extension SearchExecutor {
    public func findSimilarResults(for localIdentifier: String,
                                   excluding excluded: Set<String> = [],
                                   limit: Int = 250) async throws -> [SearchResult] {
        try await SearchRequest(query: .similar(to: localIdentifier))
            .limit(limit)
            .excluding(localIdentifiers: excluded)
            .execute(with: self)
    }
}
