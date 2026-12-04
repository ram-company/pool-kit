import Foundation

// MARK: - SearchAssetRow

extension SearchAssetRow {
    func result(score: Float) -> SearchResult {
        SearchResult(id: localIdentifier, score: score)
    }
}

// MARK: - IndexedDocument

struct IndexedDocument: Sendable {
    let asset: SearchAssetRow
    let embedding: [Float]
}
