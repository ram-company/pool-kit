public import Foundation

// MARK: - SearchError

public enum SearchError: Error, Equatable, LocalizedError, Sendable {
    case embeddingUnavailable

    public var errorDescription: String? {
        switch self {
        case .embeddingUnavailable:
            "Local search could not create an embedding for the query."
        }
    }
}
