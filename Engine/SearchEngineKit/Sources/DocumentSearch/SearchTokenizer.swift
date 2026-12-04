import Foundation

// MARK: - SearchTokenizer

/// The single tokenizer shared by every local-search path: the in-memory BM25
/// ranker, the on-disk FTS5 index, and the benchmark corpus. FTS-indexed text,
/// FTS query terms, and the in-memory ranker MUST tokenize identically or
/// prefiltered hits won't line up with ranked terms, so there is exactly one
/// implementation here rather than per-call-site copies.
public enum SearchTokenizer {

    /// Diacritic-insensitive, lowercased, split on non-alphanumerics, with
    /// single-character tokens dropped.
    ///
    /// Folding is locale-independent (`locale: nil`) on purpose: the FTS5 index
    /// tokenizes documents with SQLite `unicode61 remove_diacritics 2`, which is
    /// locale-agnostic, so a locale-sensitive fold here (e.g. Turkish `I` → `ı`)
    /// would make query terms miss the documents the index actually stored.
    public static func tokenize(_ value: String) -> [String] {
        let normalized = value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
        var tokens = [String]()
        var current = String.UnicodeScalarView()

        func flush() {
            guard !current.isEmpty else {
                return
            }
            let token = String(current)
            if token.count > 1 {
                tokens.append(token)
            }
            current.removeAll(keepingCapacity: true)
        }

        for scalar in normalized.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.append(scalar)
            } else {
                flush()
            }
        }
        flush()
        return tokens
    }
}
