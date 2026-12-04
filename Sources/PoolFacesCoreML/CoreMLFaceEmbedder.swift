public import CoreGraphics
@preconcurrency public import CoreML
public import Foundation
@_spi(PoolCLI) import IndexingPipelineKit
@_spi(PoolCLI) public import PoolFaces
import Synchronization

/// An open face model converted to Core ML: the face is turned upright and scaled so its eyes,
/// nose and mouth land where the model was trained to see them.
public final class CoreMLFaceEmbedder: FaceEmbedder {
    public let source: String
    public let revision: String
    /// The side of the square face crop the model takes, in pixels.
    public let inputSize: Int
    /// How many numbers a vector has.
    public let dimension: Int
    private let model: MLModel
    /// Core ML models are not documented as safe to call from several threads at once.
    private let turn = Mutex(())

    /// `model` is the compiled model (`.mlmodelc`); its input is `pixels`, 1 by 3 by `inputSize`
    /// by `inputSize` in 0 to 255, and its output `embedding`, `dimension` numbers.
    public init(model url: URL, source: String, revision: String, inputSize: Int, dimension: Int, units: MLComputeUnits = .cpuAndNeuralEngine) throws {
        self.source = source
        self.revision = revision
        self.inputSize = inputSize
        self.dimension = dimension
        model = try CoreMLModelConfiguration.load(computeUnits: units) { try MLModel(contentsOf: url, configuration: $0) }
    }

    /// What one face's turn through the model gave.
    enum Embedded: Sendable, Hashable {
        case vector(FaceVector)
        /// This face cannot be embedded: no landmarks to align it by, or an answer that is no vector.
        case none
        /// The model could not run just now. Nothing is known about the face.
        case failed
    }

    /// A photo's vectors from its faces' turns. One failed turn leaves the whole photo unread, so
    /// the next pass reads it again: stored as "no vector", the face would be lost to grouping for good.
    static func gathered(_ faces: [Embedded]) -> [FaceVector?]? {
        guard !faces.contains(.failed) else { return nil }
        return faces.map { if case .vector(let vector) = $0 { vector } else { nil } }
    }

    public func vectors(for photo: FacePhoto) -> [FaceVector?]? {
        let width = Double(photo.image.width), height = Double(photo.image.height)
        return Self.gathered(photo.faces.map { face in
            guard let points = FacePoints(face, imageWidth: width, imageHeight: height),
                  let transform = FacePoints.similarity(from: points.points, side: inputSize),
                  let crop = FacePoints.crop(photo.image, transform: transform, side: inputSize) else { return .none }
            return embedded(crop)
        })
    }

    /// The vector of a face already drawn at the model's size, as `FacePoints.crop` draws it.
    public func vector(for crop: CGContext) -> FaceVector? {
        if case .vector(let vector) = embedded(crop) { vector } else { nil }
    }

    func embedded(_ crop: CGContext) -> Embedded {
        let side = inputSize, plane = side * side
        guard crop.width == side, crop.height == side, let data = crop.data else { return .none }
        guard let pixels = try? MLMultiArray(shape: [1, 3, NSNumber(value: side), NSNumber(value: side)], dataType: .float32) else { return .failed }
        let bytes = data.bindMemory(to: UInt8.self, capacity: plane * 4)
        // Filled in place by the strides Core ML gives: building the array from a copy cost 3 ms a face.
        pixels.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            for y in 0..<side {
                for x in 0..<side {
                    let from = (y * side + x) * 4, to = y * strides[2] + x * strides[3]
                    buffer[to] = Float(bytes[from])
                    buffer[strides[1] + to] = Float(bytes[from + 1])
                    buffer[2 * strides[1] + to] = Float(bytes[from + 2])
                }
            }
        }
        guard let input = try? MLDictionaryFeatureProvider(dictionary: ["pixels": MLFeatureValue(multiArray: pixels)]),
              let output = turn.withLock({ _ in try? model.prediction(from: input) }) else { return .failed }
        guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue else { return .none }
        let values = Array(MLShapedArray<Float>(converting: embedding).scalars)
        guard values.count == dimension, values.allSatisfy(\.isFinite), values.contains(where: { $0 != 0 }) else { return .none }
        return .vector(FaceVector(source: source, revision: revision, confidence: nil, values: FaceVector.normalized(values)))
    }
}
