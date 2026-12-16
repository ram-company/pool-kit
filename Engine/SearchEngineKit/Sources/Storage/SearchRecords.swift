import Foundation

// MARK: - IndexedDocument

struct IndexedDocument: Sendable {
    let asset: SearchAssetRow
    let embedding: [Float]
}
