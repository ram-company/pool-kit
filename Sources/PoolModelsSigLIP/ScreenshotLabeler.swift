public import Foundation
@_spi(PoolCLI) public import PoolCategories
@_spi(PoolCLI) public import PoolModels
internal import SearchEngineKit

/// The screenshot category head and zero-shot vote, trained on SigLIP 2 B/16 vectors. Built once: its
/// zero-shot scorer embeds every category prompt the first time it labels.
@_spi(PoolCLI) public struct ScreenshotLabeler: CategoryLabeling {
    private let labeler: CategoryLabeler
    let data: URL

    /// Nil for any model but the built-in one, whose vectors the head reads. The head's file is the one
    /// `Models.install(in:)` puts in the data folder `data`.
    public init?(model: SearchModel, in data: URL) {
        guard model.isBuiltIn else { return nil }
        labeler = CategoryLabeler(embedder: Embedder.siglip2Base(textComputeMode: .cpuOnly))
        self.data = data
    }

    public var revision: String { "head\(Models.categoryClassifierVersion)|zs\(CategoryLabeler.zeroShotRevision)" }

    /// The labeler, ready to load the head, once the head's file is installed; nil until then.
    public func ready() throws(ModelError) -> ScreenshotLabeler? {
        guard Models.hasCategoryClassifier(in: data) else { return nil }
        try Models.activate(in: data)
        return self
    }

    public func labels(for vectors: [[Float]]) async throws(CategoryError) -> [PoolCategories.CategoryLabel?] {
        do {
            return try await labeler.label(vectors, modelVersion: Models.categoryClassifierVersion).map { label in
                PoolCategories.CategoryLabel(
                    category: label.category, inPool: label.joinsAlbum(), confidence: label.confidence,
                    margin: label.margin, zeroShotCategory: label.zeroShotCategory,
                )
            }
        } catch {
            throw .unreadable(error.localizedDescription)
        }
    }
}
