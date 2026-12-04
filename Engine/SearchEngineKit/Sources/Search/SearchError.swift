public import Foundation

// MARK: - SearchError

public enum SearchError: Error, Equatable, LocalizedError, Sendable {
    case sourceMissing(localIdentifier: String)
    case embeddingUnavailable
    case queryEmpty

    public var errorDescription: String? {
        switch self {
        case .sourceMissing(let localIdentifier):
            "Local search has not indexed this asset yet: \(localIdentifier)"
        case .embeddingUnavailable:
            "Local search could not create an embedding for the query."
        case .queryEmpty:
            "Local search query is empty."
        }
    }
}
