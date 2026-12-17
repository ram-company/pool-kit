@preconcurrency import CoreML
import Foundation

// MARK: - EmbeddingModel

nonisolated protocol EmbeddingModel: Sendable {
    var id: String { get }
    var corpusSignature: String { get }
    var dimension: Int { get }
    var textTokenCount: Int { get }
    var imageSize: Int { get }
}

// MARK: - CoreMLEmbeddingModel

protocol CoreMLEmbeddingModel: EmbeddingModel {
    nonisolated var descriptor: EmbeddingModelDescriptor { get }
    nonisolated var imageInputPreferredSubstrings: [String] { get }

    func prepareTokenizer() async throws
    /// Drops the tokenizer and any text-side tables so unloading the text model frees all of its memory.
    func releaseTextResources()
    func makeTextInput(text: String, context: TextInputContext) async throws -> MLFeatureProvider
    func makeImageBatchInput(images: [PlatformImage], context: ImageBatchInputContext) async throws -> ImageBatchInput
}
