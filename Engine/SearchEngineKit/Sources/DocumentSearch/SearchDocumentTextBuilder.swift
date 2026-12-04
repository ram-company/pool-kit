import Foundation

// MARK: - SearchDocumentTextBuilder

public struct SearchDocumentTextBuilder: Sendable {
    public init() { }

    public static func embeddingText(title: String?, description: String?) -> String {
        joinedUniqueParts([
            labeledValue("title", title),
            labeledValue("description", description),
        ])
    }

    /// Whether `embeddingText(title:description:)` would return anything, without
    /// building it.
    ///
    /// Callers that only need this answer must use it. Building the text costs a
    /// regex `replacingOccurrences`, a Unicode `folding`, a `Set`, and several
    /// string allocations per record — and the coverage scan asked it for every
    /// record in the library on every database change, which pinned two cores
    /// and pushed peak memory past 1.8GB.
    ///
    /// Equivalent by construction: `clean` trims whitespace and newlines and
    /// returns nil when nothing is left, so the built text is non-empty exactly
    /// when one of the inputs holds a non-whitespace character.
    public static func hasEmbeddingText(title: String?, description: String?) -> Bool {
        containsNonWhitespace(title) || containsNonWhitespace(description)
    }

    private static func containsNonWhitespace(_ value: String?) -> Bool {
        guard let value else {
            return false
        }
        return value.contains { !$0.isWhitespace }
    }

    private static func joinedUniqueParts(_ parts: [String?]) -> String {
        var seen = Set<String>()
        var cleanedParts = [String]()

        for part in parts {
            guard let cleaned = clean(part), !cleaned.isEmpty else {
                continue
            }
            let key = cleaned.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            guard seen.insert(key).inserted else {
                continue
            }
            cleanedParts.append(cleaned)
        }

        return cleanedParts.joined(separator: "\n")
    }

    private static func labeledValue(_ label: String, _ value: String?) -> String? {
        guard let cleaned = clean(value) else {
            return nil
        }
        return "\(label): \(cleaned)"
    }

    private static func clean(_ value: String?) -> String? {
        guard let value else {
            return nil
        }
        let cleaned = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression,
            )
        return cleaned.isEmpty ? nil : cleaned
    }

    public func embeddingText(for document: SearchDocument) -> String {
        Self.embeddingText(title: document.title, description: document.description)
    }

}
