@preconcurrency import CoreML
import Foundation

// MARK: - CoreMLModelLoader

enum CoreMLModelLoader {

    // MARK: Types

    /// A load token that can only be created while the process-wide model
    /// preparation permit is held.
    struct ExclusiveAccess: Sendable {

        fileprivate init() { }

        @concurrent
        func load(name: String, configuration: MLModelConfiguration) async throws -> MLModel {
            guard let compiledURL = ModelAssetResources.url(forResource: name, withExtension: "mlmodelc") else {
                throw EmbedderError.modelResourcesMissing
            }

            return try await MLModel.load(contentsOf: compiledURL, configuration: configuration)
        }
    }

    /// Which permit a preparation takes. The text-query encoder never runs on the Neural Engine, so its load does not
    /// contend with the image model's Neural Engine compile, which can take minutes after an install. Giving it its
    /// own permit keeps a search from waiting behind that compile.
    enum Lane: Sendable {
        case shared
        case textQuery
        /// The image model's Neural Engine compile after an install (about two minutes on an iPhone Air), run at low
        /// priority while a GPU copy of the model serves the foreground. Its own permit keeps a foreground load from
        /// waiting behind it.
        case neuralEngineUpgrade

        var gate: CoreMLModelPreparationGate {
            switch self {
            case .shared: .shared
            case .textQuery: .textQuery
            case .neuralEngineUpgrade: .neuralEngineUpgrade
            }
        }
    }

    // MARK: Static Functions

    @concurrent
    static func withExclusivePreparation<Value: Sendable>(lane: Lane = .shared,
                                                          @_inheritActorContext operation:
                                                          @escaping @isolated(any) @Sendable (ExclusiveAccess) async throws
                                                              -> Value) async throws -> Value {
        try await lane.gate.withPermit {
            try await operation(ExclusiveAccess())
        }
    }

}
