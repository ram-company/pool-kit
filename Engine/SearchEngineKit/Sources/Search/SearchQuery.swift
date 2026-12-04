import Foundation

// MARK: - SearchQuery

/// What to search for. Every query runs a vDSP cosine search over the
/// in-memory vector matrix.
public enum SearchQuery: Equatable, Sendable {
    case text(String)
    case similar(to: String)

    // MARK: Computed Properties

    var isEmpty: Bool {
        switch self {
        case .text(let text):
            Self.normalizedText(text) == nil
        case .similar(let localIdentifier):
            localIdentifier.isEmpty
        }
    }

    var text: String? {
        switch self {
        case .text(let text):
            Self.normalizedText(text)
        case .similar:
            nil
        }
    }

    var similarSourceLocalIdentifier: String? {
        switch self {
        case .text:
            nil
        case .similar(let localIdentifier):
            localIdentifier.isEmpty ? nil : localIdentifier
        }
    }

    // MARK: Static Functions

    private static func normalizedText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
