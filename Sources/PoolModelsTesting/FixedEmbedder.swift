public import CoreGraphics
@_spi(PoolCLI) public import PoolModels

/// A backend for tests: every photo gets `imageVector`, and each text the vector given for it.
@_spi(PoolCLI) public struct FixedEmbedder: EmbeddingBackend {
    public let imageVector: [Float]
    public let textVectors: [String: [Float]]
    public let imageSide: CGFloat
    public let batchSize: Int

    public init(imageVector: [Float], textVectors: [String: [Float]] = [:], imageSide: CGFloat = 224, batchSize: Int = 8) {
        self.imageVector = imageVector
        self.textVectors = textVectors
        self.imageSide = imageSide
        self.batchSize = batchSize
    }

    public func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        Encoder(vector: imageVector, batchSize: batchSize)
    }

    /// A text it was given no vector for fails to load, as a model would.
    public func embed(text: String) async throws(ModelError) -> [Float] {
        guard let vector = textVectors[text] else { throw .loadFailed("no vector for \(text)") }
        return vector
    }

    struct Encoder: ImageEncoding {
        let vector: [Float]
        let batchSize: Int

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            images.map { _ in vector }
        }
    }
}
