public import Foundation
@_spi(PoolCLI) public import PoolCategories
@_spi(PoolCLI) public import PoolModels
internal import SearchEmbeddingKit
import Synchronization

/// The screenshot category head and zero-shot vote, trained on SigLIP 2 B/16 vectors. Reused per
/// model folder so its zero-shot prompt prototypes are embedded once per process, and its private
/// text encoder is unloaded immediately after building them.
@_spi(PoolCLI) public struct ScreenshotLabeler: CategoryLabeling {
    private static let cached = Mutex<[URL: (labeler: CategoryLabeler, embedder: Embedder)]>([:])

    private let labeler: CategoryLabeler
    private let embedder: Embedder
    let data: URL

    /// Nil for any model but the built-in one, whose vectors the head reads. The head's file is the one
    /// `Models.install(in:)` puts in the data folder `data`.
    public init?(model: SearchModel, in data: URL) {
        guard model.isBuiltIn else { return nil }
        let key = data.standardizedFileURL
        let entry = Self.cached.withLock { cache -> (labeler: CategoryLabeler, embedder: Embedder) in
            if let existing = cache[key] { return existing }
            let embedder = Embedder.siglip2Base(textComputeMode: .cpuOnly)
            let created = (CategoryLabeler(embedder: embedder), embedder)
            cache[key] = created
            return created
        }
        labeler = entry.labeler
        embedder = entry.embedder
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
            let labels = try await labeler.label(vectors, modelVersion: Models.categoryClassifierVersion).map { label in
                PoolCategories.CategoryLabel(
                    category: label.category, inPool: label.joinsAlbum(), confidence: label.confidence,
                    margin: label.margin, zeroShotCategory: label.zeroShotCategory,
                )
            }
            // The zero-shot prototypes stay cached inside `labeler`; release the private text model weights now.
            await embedder.unloadTextModel()
            return labels
        } catch {
            throw .unreadable(error.localizedDescription)
        }
    }
}
