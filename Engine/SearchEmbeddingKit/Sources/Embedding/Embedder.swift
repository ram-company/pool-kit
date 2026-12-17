@preconcurrency import CoreML
import Foundation
@_spi(PoolCLI) import IndexingPipelineKit
#if canImport(UIKit)
@preconcurrency public import UIKit
#else
public import CoreGraphics
#endif

// MARK: - Embedder

@EmbeddingActor
public final class Embedder {

    // MARK: Static Properties

    /// Compute units for the text-query encoder while the app is in the foreground.
    ///
    /// `.foreground` (.all) runs on the Neural Engine but pays a multi-second
    /// cold ANE specialization on load (~6 s on first launch; the on-disk cache
    /// is written lazily, so a quick force-quit can interrupt it and the next
    /// launch recompiles — only after a few launches does it stick). `.cpuAndGPU`
    /// skips ANE specialization entirely (~200 ms cold load, no cache
    /// dependency), and for a single short query the inference difference is
    /// negligible. Flip this single value to A/B via the
    /// `text search model loaded`/`warmed up` timings.
    private static let foregroundTextComputeMode = IndexingComputeMode.cpuAndGPU

    /// iOS refuses GPU work from an app that is not in the foreground ("Insufficient Permission (to submit GPU work
    /// from background)"), so a query made then runs on the CPU.
    private static let backgroundTextComputeMode = IndexingComputeMode.cpuOnly

    // MARK: Static Properties

    #if DEBUG
    /// `-PoolDebugImageComputeUnits all|ane|gpu|cpu`: every image model load this launch uses these compute units,
    /// to measure the Neural Engine compile against the other paths on a phone.
    nonisolated static var debugImageComputeMode: IndexingComputeMode? {
        UserDefaults.standard.string(forKey: "PoolDebugImageComputeUnits").flatMap(IndexingComputeMode.init(debugName:))
    }

    /// `-PoolDebugImageLoadProbe ane,gpu,cpu`: loads the image model once per listed compute-unit setting, in order,
    /// and logs the load time and two full-batch predictions on `images` (the newest library pictures, packed the way
    /// indexing packs them; a blank batch when none load). Logs timings only, never anything about a picture.
    public nonisolated static func runImageLoadProbe(_ names: String, images: [PlatformImage] = []) async {
        let modes = names.split(separator: ",").compactMap { IndexingComputeMode(debugName: String($0)) }
        let model = SigLIP2BasePatch16_224EmbeddingModel()
        for mode in modes {
            do {
                let line = try await CoreMLModelLoader.withExclusivePreparation { access in
                    let clock = ContinuousClock()
                    let loadStart = clock.now
                    let loaded = try await CoreMLModelConfiguration.load(computeUnits: mode.mlComputeUnits) {
                        try await access.load(name: model.descriptor.imageBatchModelName, configuration: $0)
                    }
                    let loadMs = (clock.now - loadStart) / .milliseconds(1)
                    var shape = [NSNumber]()
                    var inputName = "colorImage"
                    for (name, description) in loaded.modelDescription.inputDescriptionsByName {
                        if let constraint = description.multiArrayConstraint, constraint.shape.count == 4 {
                            shape = constraint.shape
                            inputName = name
                        }
                    }
                    let input = try MLMultiArray(shape: shape, dataType: .float32)
                    let batchSize = shape.first?.intValue ?? 0
                    let real = Array(images.prefix(batchSize))
                    if !real.isEmpty {
                        _ = try await model.makeImageBatchInput(
                            images: real,
                            context: ImageBatchInputContext(inputName: inputName, batchSize: batchSize, multiArray: input),
                        )
                    }
                    let provider = try MLDictionaryFeatureProvider(dictionary: [
                        inputName: MLFeatureValue(multiArray: input)
                    ])
                    var predictMs = [Int]()
                    for _ in 0..<2 {
                        let start = clock.now
                        _ = try await loaded.prediction(from: provider)
                        predictMs.append(Int((clock.now - start) / .milliseconds(1)))
                    }
                    return "mode=\(mode) loadMs=\(Int(loadMs)) batch=\(batchSize) images=\(real.count) predictMs=\(predictMs.map(String.init).joined(separator: ","))"
                }
                log.info("ImageLoadProbe \(line) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
            } catch {
                log.info("ImageLoadProbe mode=\(mode) failed error=\(error.localizedDescription)")
            }
        }
        log.info("ImageLoadProbe done")
    }
    #endif

    // MARK: Computed Properties

    public var isImageModelLoaded: Bool {
        engine.isImageModelLoaded
    }

    public var isTextModelLoaded: Bool {
        engine.isTextModelLoaded
    }

    public var thermalBackoffStats: ThermalBackoffStats {
        engine.thermalBackoffStats
    }

    /// Whether the loaded image model is a GPU copy standing in while the Neural Engine version compiles.
    public var isImageModelStandIn: Bool {
        engine.isImageModelStandIn
    }

    // MARK: Properties

    public nonisolated let dimension: Int
    public nonisolated let corpusSignature: String
    public nonisolated let imageSize: Int

    /// Set by a host that knows its own best text engine. A command-line process that answers one
    /// query and exits does best on the CPU: 0.02 s to load and answer on an M4 Pro, where the GPU
    /// takes 0.13 s. Nil keeps the app's scene-based choice.
    nonisolated let textComputeModeOverride: IndexingComputeMode?

    package nonisolated static var siglip2CorpusSignature: String {
        SigLIP2BasePatch16_224EmbeddingModel.modelCorpusSignature
    }

    package nonisolated let inferenceScheduler: InferenceScheduler
    nonisolated let model: any CoreMLEmbeddingModel

    private let engine: CoreMLEmbeddingEngine

    // MARK: Lifecycle

    nonisolated init(model: any CoreMLEmbeddingModel, textComputeMode: IndexingComputeMode? = nil) {
        self.model = model
        textComputeModeOverride = textComputeMode
        dimension = model.dimension
        corpusSignature = model.corpusSignature
        imageSize = model.imageSize
        let inferenceScheduler = InferenceScheduler()
        self.inferenceScheduler = inferenceScheduler
        engine = CoreMLEmbeddingEngine(
            model: model,
            inferenceScheduler: inferenceScheduler,
        )
    }

    // MARK: Static Functions

    public nonisolated static func siglip2Base(textComputeMode: IndexingComputeMode? = nil) -> Embedder {
        Embedder(model: SigLIP2BasePatch16_224EmbeddingModel(), textComputeMode: textComputeMode)
    }

    @MainActor
    private static func currentSceneMode() -> IndexingComputeMode {
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes
        let anyForeground = scenes.contains { scene in
            scene.activationState == .foregroundActive
                || scene.activationState == .foregroundInactive
        }
        return anyForeground ? .foreground : .background
        #else
        // macOS lets any process submit GPU and Neural Engine work.
        return .foreground
        #endif
    }

    private static func sceneTextComputeMode() async -> IndexingComputeMode {
        await currentSceneMode() == .foreground ? foregroundTextComputeMode : backgroundTextComputeMode
    }

    // MARK: Functions

    @discardableResult
    public func prepareForImageIndexing(mode overrideMode: IndexingComputeMode? = nil) async throws -> Int {
        var mode =
            if let overrideMode {
                overrideMode
            } else {
                await Self.currentSceneMode()
            }
        #if DEBUG
        if let debugMode = Self.debugImageComputeMode {
            mode = debugMode
        }
        #endif
        try await engine.prepare(mode: mode)
        guard let batchSize = engine.imageBatchSize else {
            throw EmbedderError.modelResourcesMissing
        }
        return batchSize
    }

    /// Waits for the background Neural Engine compile a GPU stand-in started, if one is running.
    public func waitForNeuralEngineUpgrade() async {
        await engine.waitForNeuralEngineUpgrade()
    }

    /// Lets a GPU stand-in go at once, when the system asks for memory. Batches then wait for the Neural Engine
    /// version, which takes its place when compiled.
    public func releaseGPUStandIn() {
        engine.standInHeard(.memoryWarning)
    }

    /// Whether the app is in the background, where iOS refuses the GPU: a GPU stand-in then stays loaded and takes no
    /// batch, and takes them again in the foreground while the Neural Engine version is not there.
    public func setGPUStandInHeld(_ held: Bool) {
        engine.standInHeard(held ? .enteredBackground : .enteredForeground)
    }

    public func loadTextModel() async throws {
        try await engine.prepareTextSearch(mode: await textComputeMode())
    }

    /// Loads the text model and runs a throwaway prediction so the first
    /// real query doesn't pay the model's compile/first-run cost. Use from
    /// background prewarm paths; `loadTextModel()` only loads.
    public func prewarmTextModel() async throws {
        try await engine.prewarmTextSearch(mode: await textComputeMode())
    }

    #if DEBUG
    /// DEBUG: runs the text-prep benchmark (load + cold/warm prediction across
    /// compute-unit modes). See `CoreMLEmbeddingEngine.benchmarkTextPreparation`.
    public func benchmarkTextPreparation() async -> [TextPrepBenchmarkResult] {
        await engine.benchmarkTextPreparation()
    }
    #endif

    public func unloadImageModel() {
        engine.unloadImageModel()
    }

    /// Whether this install has compiled the image model for `mode`'s Neural Engine load: the first load after an
    /// install compiles it, about 30 s on an iPhone 17 Pro Max, and later ones take well under a second.
    package func isImageModelCompiled(mode: IndexingComputeMode) -> Bool {
        engine.isImageModelCompiled(mode: mode)
    }

    public func unloadTextModel() {
        engine.unloadTextModel()
    }

    public func embed(text: String...) async throws -> [[Float]] {
        guard engine.isTextModelLoaded else {
            throw EmbedderError.modelNotLoaded(kind: .text)
        }
        let mode = await textComputeMode()
        do {
            return try await engine.embed(text: text, mode: mode)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The app can leave the foreground while a GPU prediction is under way. Retry once on the CPU.
            let retryMode = await textComputeMode()
            guard mode != Self.backgroundTextComputeMode, retryMode == Self.backgroundTextComputeMode else {
                throw error
            }
            log.info("LocalSearch: text query retried on the CPU after leaving the foreground")
            return try await engine.embed(text: text, mode: retryMode)
        }
    }

    public func embed(image: PlatformImage...) async throws -> [[Float]?] {
        guard engine.isImageModelLoaded else {
            throw EmbedderError.modelNotLoaded(kind: .image)
        }
        return try await engine.embed(image: image)
    }

    /// Embeds images in the model's fixed-size batches. The model always runs a full
    /// batch, so callers that have several images should pass them together.
    public func embed(images: [PlatformImage]) async throws -> [[Float]?] {
        guard engine.isImageModelLoaded else {
            throw EmbedderError.modelNotLoaded(kind: .image)
        }
        return try await engine.embed(image: images)
    }

    package func prepareImageBatch(_ images: [PlatformImage]) async throws -> ImageBatchInput {
        try await engine.prepareImageBatch(images)
    }

    package func runImageBatchPrediction(_ input: ImageBatchInput) async throws -> [[Float]?] {
        try await engine.runImageBatchPrediction(input)
    }

    private func textComputeMode() async -> IndexingComputeMode {
        if let textComputeModeOverride {
            return textComputeModeOverride
        }
        return await Self.sceneTextComputeMode()
    }

}
