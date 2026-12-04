import Foundation

// MARK: - LocalSearchModelAvailability

/// Whether SigLIP models can be loaded right now, either from a downloaded
/// asset or from the app bundle.
public enum LocalSearchModelAvailability {

    // MARK: Static Properties

    private static let descriptor = SigLIP2BasePatch16_224EmbeddingModel.modelDescriptor

    // MARK: Static Properties

    /// SigLIP image encoder used to index screenshots.
    public static var isImageModelAvailable: Bool {
        ModelAssetResources.url(
            forResource: descriptor.imageBatchModelName,
            withExtension: "mlmodelc",
        ) != nil
    }

    /// SigLIP text encoder used to embed search queries.
    public static var isQueryModelAvailable: Bool {
        ModelAssetResources.url(
            forResource: descriptor.textModelName,
            withExtension: "mlmodelc",
        ) != nil
    }
}
