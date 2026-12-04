import Foundation

// MARK: - SearchRequest

/// A composable description of a local search.
///
/// ```swift
/// let hits = try await SearchRequest(query: .text("boarding pass"))
///     .limit(50)
///     .excluding(localIdentifiers: hiddenIDs)
///     .execute(with: index)
/// ```
public struct SearchRequest: Equatable, Sendable {
    public static let defaultLimit = 350

    public private(set) var query: SearchQuery
    public private(set) var limit: Int?
    public private(set) var excludedLocalIdentifiers: Set<String>?
    public private(set) var allowedLocalIdentifiers: Set<String>?

    /// Creates a search request with no result cap and no exclusions.
    public init(query: SearchQuery) {
        self.query = query
    }

    /// Returns a copy that caps the number of results.
    public func limit(_ limit: Int) -> Self {
        var copy = self
        copy.limit = limit
        return copy
    }

    /// Returns a copy that only surfaces results from the given local identifiers.
    /// Repeated calls intersect, so a request can only ever narrow its scope.
    public func restricted(to localIdentifiers: Set<String>) -> Self {
        var copy = self
        copy.allowedLocalIdentifiers = copy.allowedLocalIdentifiers?.intersection(localIdentifiers) ?? localIdentifiers
        return copy
    }

    /// Returns a copy that excludes the union of every set of local identifiers.
    public func excluding(localIdentifiers identifiers: Set<String>...) -> Self {
        var copy = self
        let combined = identifiers.reduce(into: Set<String>()) { result, ids in
            result.formUnion(ids)
        }
        copy.excludedLocalIdentifiers = (copy.excludedLocalIdentifiers ?? []).union(combined)
        return copy
    }

    /// Executes the request against an on-device index.
    ///
    /// Production callers pass a concrete `Index`. The parameter type is the
    /// `SearchExecutor` protocol so DI containers and tests can substitute
    /// a fake without subclassing the `Index` actor.
    public func execute(with index: any SearchExecutor) async throws -> [SearchResult] {
        try await index.execute(self)
    }
}
