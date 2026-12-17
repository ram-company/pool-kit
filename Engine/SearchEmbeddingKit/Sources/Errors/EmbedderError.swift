public import Foundation

// MARK: - EmbedderError

public enum EmbedderError: Error, Equatable, LocalizedError, Sendable {
    case modelResourcesMissing
    case tokenizerResourcesMissing
    case modelNotLoaded(kind: ModelKind)
    case embeddingUnavailable
    case imagePreprocessingFailed

    // MARK: Computed Properties

    public var errorDescription: String? {
        switch self {
        case .modelResourcesMissing:
            "Local search model resources are missing."
        case .tokenizerResourcesMissing:
            "Local search tokenizer resources are missing."
        case .modelNotLoaded(let kind):
            "Embedder \(kind == .image ? "image" : "text") model is not loaded. Call load() or load\(kind == .image ? "Image" : "Text")Model() first."
        case .embeddingUnavailable:
            "Local search could not create an embedding."
        case .imagePreprocessingFailed:
            "Local search could not prepare the image for embedding."
        }
    }
}
