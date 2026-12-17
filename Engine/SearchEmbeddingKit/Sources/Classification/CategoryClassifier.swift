@preconcurrency import CoreML
import Foundation
@_spi(PoolCLI) import IndexingPipelineKit

// MARK: - CategoryClassifier

/// Runs the downloadable category-classifier head over stored SigLIP image
/// embeddings. Model preparation shares SearchEngineKit's process-wide preparation
/// gate. Prediction shares the embedding engine's scheduler so Core ML model
/// calls remain serial and background classification cannot raise peak memory
/// by overlapping interactive or indexing inference.
///
/// The head is download-only (never bundled), so `prepare(modelVersion:)` throws
/// `EmbedderError.modelResourcesMissing` when the selected installed version
/// cannot be loaded or does not carry usable class metadata.
@EmbeddingActor
package final class CategoryClassifier {

    // MARK: Types

    package struct Prediction: Sendable {
        /// Top-1 class name, taken from the model's baked-in class list.
        package let category: String
        /// Top-1 softmax probability.
        package let confidence: Float
        /// Top-1 minus top-2 probability - feeds the conservative gate.
        package let margin: Float
    }

    // MARK: Static Properties

    /// Matches the flexible batch upper bound baked into the exported model.
    package nonisolated static let maxBatchSize = 512

    /// Resolves `category_classifier.mlmodelc` from the installed model assets.
    nonisolated private static let modelName = "category_classifier"
    nonisolated private static let inputName = "embedding"
    nonisolated private static let outputName = "probabilities"
    nonisolated private static let inputDimension = 768

    // MARK: Properties

    private var model: MLModel?
    private var loadedModelVersion: Int?
    private var classes = [String]()

    private nonisolated let inferenceScheduler: InferenceScheduler

    // MARK: Lifecycle

    package nonisolated init(inferenceScheduler: InferenceScheduler) {
        self.inferenceScheduler = inferenceScheduler
    }

    // MARK: Static Functions

    package nonisolated static func shouldLoadModel(hasModel: Bool,
                                            loadedModelVersion: Int?,
                                            requestedModelVersion: Int) -> Bool {
        !hasModel || loadedModelVersion != requestedModelVersion
    }

    /// Reads the `classes` JSON array baked into the model's user-defined
    /// metadata at export time, so the client stays in sync with head changes
    /// (new or reordered classes) without a code change.
    nonisolated private static func readClasses(from model: MLModel) -> [String] {
        guard let creatorMetadata = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String],
              let json = creatorMetadata["classes"],
              let data = json.data(using: .utf8),
              let classes = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return classes
    }

    // MARK: Functions

    /// Loads the classifier model and its class list once per asset version.
    /// Throws `EmbedderError.modelResourcesMissing` when the asset is not
    /// installed yet or carries no usable class list.
    package func prepare(modelVersion: Int) async throws {
        guard Self.shouldLoadModel(
            hasModel: model != nil,
            loadedModelVersion: loadedModelVersion,
            requestedModelVersion: modelVersion,
        ) else {
            return
        }

        try await CoreMLModelLoader.withExclusivePreparation { @EmbeddingActor access in
            guard Self.shouldLoadModel(
                hasModel: self.model != nil,
                loadedModelVersion: self.loadedModelVersion,
                requestedModelVersion: modelVersion,
            ) else {
                return
            }

            let loaded = try await CoreMLModelConfiguration.load {
                try await access.load(name: Self.modelName, configuration: $0)
            }
            try Task.checkCancellation()
            let resolvedClasses = Self.readClasses(from: loaded)
            guard resolvedClasses.count >= 2 else {
                throw EmbedderError.modelResourcesMissing
            }
            self.model = loaded
            self.loadedModelVersion = modelVersion
            self.classes = resolvedClasses
        }
    }

    /// Classifies L2-normalized 768-d embeddings, one prediction per input in
    /// order. Splits the work into `maxBatchSize` chunks internally.
    package func classify(_ embeddings: [[Float]], modelVersion: Int) async throws -> [Prediction] {
        guard !embeddings.isEmpty else {
            return []
        }
        try await prepare(modelVersion: modelVersion)
        guard let model else {
            throw EmbedderError.modelResourcesMissing
        }
        let classes = classes

        var results = [Prediction]()
        results.reserveCapacity(embeddings.count)
        for chunk in embeddings.chunked(into: Self.maxBatchSize) {
            results.append(contentsOf: try await Self.runPrediction(
                chunk,
                model: model,
                classes: classes,
                inferenceScheduler: inferenceScheduler,
            ))
        }
        return results
    }

}

// MARK: - Off-actor prediction

extension CategoryClassifier {

    nonisolated fileprivate static func runPrediction(_ embeddings: [[Float]],
                                                      model: MLModel,
                                                      classes: [String],
                                                      inferenceScheduler: InferenceScheduler) async throws -> [Prediction] {
        let batchSize = embeddings.count
        let dimension = inputDimension
        let multiArray = try MLMultiArray(
            shape: [NSNumber(value: batchSize), NSNumber(value: dimension)],
            dataType: .float32,
        )
        let pointer = multiArray.dataPointer.bindMemory(to: Float.self, capacity: multiArray.count)
        for (row, embedding) in embeddings.enumerated() {
            let limit = min(embedding.count, dimension)
            let destination = pointer.advanced(by: row * dimension)
            embedding.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    destination.update(from: base, count: limit)
                }
            }
            for index in limit..<dimension {
                destination[index] = 0
            }
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            inputName: MLFeatureValue(multiArray: multiArray)
        ])
        let output = try await inferenceScheduler.run(priority: .background) {
            try await model.prediction(from: provider)
        }
        try Task.checkCancellation()
        guard let probabilities = output.featureValue(for: outputName)?.multiArrayValue else {
            throw SearchError.embeddingUnavailable
        }
        return decode(probabilities, batchSize: batchSize, classes: classes)
    }

    nonisolated fileprivate static func decode(_ probabilities: MLMultiArray,
                                               batchSize: Int,
                                               classes: [String]) -> [Prediction] {
        let classCount = classes.count
        guard classCount > 0, batchSize > 0, probabilities.count >= batchSize * classCount else {
            return []
        }
        let values = floats(from: probabilities)

        var predictions = [Prediction]()
        predictions.reserveCapacity(batchSize)
        for row in 0..<batchSize {
            let base = row * classCount
            var topIndex = 0
            var topProbability: Float = -1
            var secondProbability: Float = -1
            for index in 0..<classCount {
                let probability = values[base + index]
                if probability > topProbability {
                    secondProbability = topProbability
                    topProbability = probability
                    topIndex = index
                } else if probability > secondProbability {
                    secondProbability = probability
                }
            }
            predictions.append(Prediction(
                category: classes[topIndex],
                confidence: topProbability,
                margin: topProbability - max(secondProbability, 0),
            ))
        }
        return predictions
    }

    nonisolated private static func floats(from multiArray: MLMultiArray) -> [Float] {
        let count = multiArray.count
        var result = [Float](repeating: 0, count: count)
        switch multiArray.dataType {
        case .float32:
            let pointer = multiArray.dataPointer.bindMemory(to: Float.self, capacity: count)
            result.withUnsafeMutableBufferPointer { buffer in
                buffer.baseAddress!.update(from: pointer, count: count)
            }

        case .float16:
            let pointer = multiArray.dataPointer.bindMemory(to: Float16.self, capacity: count)
            for index in 0..<count {
                result[index] = Float(pointer[index])
            }

        case .double:
            let pointer = multiArray.dataPointer.bindMemory(to: Double.self, capacity: count)
            for index in 0..<count {
                result[index] = Float(pointer[index])
            }

        default:
            for index in 0..<count {
                result[index] = multiArray[index].floatValue
            }
        }
        return result
    }
}
