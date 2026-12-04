public import CoreGraphics
@_spi(PoolCLI) public import PoolModels

/// A converted model. Loading is kept as a result, so a host that only reads its index works while
/// the files are missing and the error surfaces at the first embedding.
@_spi(PoolCLI) public struct ConvertedBackend: EmbeddingBackend {
    let loaded: Result<ConvertedModel, ModelError>

    public init(loaded: Result<ConvertedModel, ModelError>) {
        self.loaded = loaded
    }

    public var imageSide: CGFloat { CGFloat((try? loaded.get())?.manifest.imageSize ?? 224) }
    /// The order the model's calibration measured on this device, else the order measured on a Mac.
    public var encoderOrder: [ComputeUnits] {
        guard let measured = (try? loaded.get())?.engines?.image, !measured.isEmpty else { return [.neuralEngine, .gpu] }
        return measured
    }

    public func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        try await loaded.get().imageEncoder(units: units.coreML)
    }

    public func embed(text: String) async throws(ModelError) -> [Float] {
        try await loaded.get().embed(text: text)
    }
}
