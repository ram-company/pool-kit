public import CoreGraphics
public import Foundation
@_spi(PoolCLI) public import PoolModels
internal import SearchEngineKit
#if canImport(UIKit)
internal import UIKit
#endif

/// Pool's SigLIP 2 export, through the engine.
final class SigLIPImageEncoder: ImageEncoding {
    let embedder: Embedder
    let batchSize: Int

    init(embedder: Embedder, batchSize: Int) {
        self.embedder = embedder
        self.batchSize = batchSize
    }

    func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
        do {
            #if canImport(UIKit)
            // The engine takes UIImage on iOS; a CGImage wraps at scale 1, upright.
            return try await embedder.embed(images: images.map { UIImage(cgImage: $0) })
            #else
            return try await embedder.embed(images: images)
            #endif
        } catch {
            throw ModelError(loading: error)
        }
    }

    func settle() async { await embedder.waitForNeuralEngineUpgrade() }
    func unload() async { await embedder.unloadImageModel() }
}

/// Pool's SigLIP 2 export through the engine, which keeps its own choice of compute units. It reads
/// the files `Models.install(in:)` put in the data folder `data`.
@_spi(PoolCLI) public struct SigLIPBackend: EmbeddingBackend {
    let data: URL
    let text: Embedder
    let usesGPU: Bool

    /// Without `usesGPU` no encoder touches the GPU, not even as a stand-in while the Neural Engine
    /// compiles: iOS refuses the GPU to an app in the background.
    public init(in data: URL, usesGPU: Bool = true) {
        self.data = data
        self.usesGPU = usesGPU
        text = Embedder.siglip2Base(textComputeMode: .cpuOnly)
    }

    public var imageSide: CGFloat { CGFloat(text.imageSize) }

    public var encoderOrder: [ComputeUnits] { usesGPU ? [.neuralEngine, .gpu] : [.neuralEngine] }

    public func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        try Models.activate(in: data)
        return try await loadImageEncoder(units)
    }

    private func loadImageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        let mode = mode(for: units)
        do {
            let embedder = Embedder.siglip2Base()
            let batchSize = try await embedder.prepareForImageIndexing(mode: mode)
            return SigLIPImageEncoder(embedder: embedder, batchSize: batchSize)
        } catch {
            throw .loadFailed(error.localizedDescription)
        }
    }

    /// The first encoder's load, once per install: on iOS a Neural Engine compile the pass would otherwise wait for,
    /// on a Mac the compile behind the GPU stand-in. The same load as the pass's, so Core ML compiles it once. It needs
    /// only the image model's files, so it can run while the rest of an install is still on its way.
    public func compileImageEncoder() async throws(ModelError) {
        guard await needsImageEncoderCompile() else { return }
        try Models.activateImageModel(in: data)
        let encoder = try await loadImageEncoder(encoderOrder.first ?? .neuralEngine)
        await encoder.settle()
        await encoder.unload()
        // Behind a Mac's GPU stand-in the compile runs apart, and a failed one only logs: the engine marks the ones that end well.
        if await needsImageEncoderCompile() { throw .loadFailed("The model's Neural Engine compile did not finish.") }
    }

    /// Only a Neural Engine load compiles, and only the first after an install: the engine marks each one it finishes.
    /// True from the moment the image model's files are placed, before the install is complete.
    public func needsImageEncoderCompile() async -> Bool {
        let units = encoderOrder.first ?? .neuralEngine
        guard units == .neuralEngine || units == .all, Models.isImageModelPlaced(in: data) else { return false }
        return await !text.isImageModelCompiled(mode: mode(for: units))
    }

    private func mode(for units: ComputeUnits) -> IndexingComputeMode {
        switch (units, usesGPU) {
        case (.all, true): .foreground
        case (.neuralEngine, true): .foregroundNoGPU
        case (.gpu, true): .cpuAndGPU
        case (.all, false), (.neuralEngine, false): .background
        case (.gpu, false), (.cpu, _): .cpuOnly
        }
    }

    public func embed(text value: String) async throws(ModelError) -> [Float] {
        try Models.activate(in: data)
        do {
            try await text.loadTextModel()
            guard let vector = try await text.embed(text: value).first else { throw ModelError.loadFailed("no text vector") }
            return vector
        } catch {
            throw ModelError(loading: error)
        }
    }
}
