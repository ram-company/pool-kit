import Foundation

// MARK: - EmbeddingModelDescriptor

struct EmbeddingModelDescriptor: Equatable, Sendable {
    let imageBatchModelName: String
    let textModelName: String
    let textTokenCount: Int
    let imageSize: Int
    let dimension: Int
}
