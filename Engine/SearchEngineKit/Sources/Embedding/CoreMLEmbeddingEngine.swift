import Accelerate
@preconcurrency import CoreML
import Foundation
@_spi(PoolCLI) import IndexingPipelineKit
import os

private let signposter = OSSignposter(subsystem: "com.pool.local-search", category: "inference")

// MARK: - CoreMLEmbeddingEngine

@EmbeddingActor
final class CoreMLEmbeddingEngine {

    // MARK: Static Properties

    private static let textWarmupQuery = " "

    // MARK: Static Properties

    /// GPU-first image model loads (`ImageModelLoadPlan`). DEBUG `-PoolDebugImageGPUFirst NO` turns them off to
    /// measure the old path.
    private static var gpuFirstEnabled: Bool {
        #if DEBUG
        if UserDefaults.standard.object(forKey: "PoolDebugImageGPUFirst") != nil {
            return UserDefaults.standard.bool(forKey: "PoolDebugImageGPUFirst")
        }
        #endif
        return true
    }

    // MARK: Computed Properties

    /// True too for a GPU stand-in let go early: its batches wait for the Neural Engine version.
    var isImageModelLoaded: Bool {
        imageComputeMode != nil
    }

    var isImageModelStandIn: Bool {
        standIn != nil
    }

    var isTextModelLoaded: Bool {
        textModel != nil
    }

    var thermalBackoffStats: ThermalBackoffStats {
        inferenceScheduler.thermalBackoffStats
    }

    // MARK: Properties

    let dimension: Int

    private(set) var imageBatchSize: Int?
    private(set) var imageComputeMode: IndexingComputeMode?

    private(set) var textComputeMode: IndexingComputeMode?

    /// Set while a CPU + GPU copy stands in for `imageComputeMode` and the Neural Engine version compiles in the
    /// background (`ImageModelLoadPlan.gpuStandIn`). `imageModel` is the copy until it is released.
    private var standIn: GPUStandIn?

    private var imageModel: MLModel?
    private var imageInputPool: MLMultiArrayPool?
    private var textModel: MLModel?
    private var textPreparationGeneration: UInt = 0
    /// Bumped by a deliberate image model unload (sign-out, a model change, memory), so a load that was in flight
    /// then is dropped instead of stored over it.
    private var imagePreparationGeneration: UInt = 0
    /// The background Neural Engine compile that replaces the stand-in, and the mode it compiles.
    private var neuralEngineUpgradeTask: Task<Void, Never>?
    private var neuralEngineUpgradeMode: IndexingComputeMode?
    private var neuralEngineUpgradeStart = SuspendingClock.now
    /// Counts the app's returns to the foreground, so a GPU refusal from before one does not hold the copy after it.
    private var foregroundReturns: UInt = 0
    private let compileMarker = NeuralEngineCompileMarker()

    private var imageInputName = "colorImage"
    private var imageOutputFeatureName = "embedding"
    private var textOutputFeatureName = "embedding"
    /// The loaded text model's input-feature names, resolved once at load. The
    /// names are fixed for the loaded model, so caching them avoids rebuilding
    /// the array from the description dictionary on every query.
    private var textInputNames = [String]()

    private let model: any CoreMLEmbeddingModel
    private let descriptor: EmbeddingModelDescriptor
    private let inferenceScheduler: InferenceScheduler
    private let textInputPool: MLMultiArrayPool
    private let textAttentionMaskPool: MLMultiArrayPool
    private var textEmbeddingCache = [String: [Float]]()
    private var textEmbeddingCacheOrder = [String]()

    // MARK: Lifecycle

    nonisolated init(model: any CoreMLEmbeddingModel,
                     inferenceScheduler: InferenceScheduler) {
        self.model = model
        self.inferenceScheduler = inferenceScheduler
        descriptor = model.descriptor
        dimension = model.descriptor.dimension
        let textInputShape = [NSNumber(value: 1), NSNumber(value: model.descriptor.textTokenCount)]
        textInputPool = MLMultiArrayPool(shape: textInputShape, dataType: .int32)
        textAttentionMaskPool = MLMultiArrayPool(shape: textInputShape, dataType: .int32)
    }

    // MARK: Static Functions

    nonisolated private static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds * 1000 + attoseconds / 1_000_000_000_000_000)
    }

    nonisolated private static func batchSize(from model: MLModel) -> Int? {
        for description in model.modelDescription.inputDescriptionsByName.values {
            if let constraint = description.multiArrayConstraint {
                let shape = constraint.shape.map(\.intValue)
                if shape.count == 4 {
                    return shape[0]
                }
            }
        }
        return nil
    }

    /// Resolves the input-feature name for an image model, looking for
    /// one whose lowercased name contains any of the model's preferred
    /// substrings (e.g. `["colorimage", "image"]`). Falls back to
    /// `"colorImage"`.
    nonisolated private static func resolveImageInputName(on model: MLModel,
                                                          preferring substrings: [String]) -> String {
        ModelInputNames.selectInputName(
            from: Array(model.modelDescription.inputDescriptionsByName.keys),
            preferredSubstrings: substrings,
        ) ?? "colorImage"
    }

    /// Resolves the output-feature name by inspecting the model's
    /// output descriptions once. Preferred names first, then any
    /// multi-array output. Falls back to `"embedding"`.
    nonisolated private static func resolveOutputFeatureName(on model: MLModel) -> String {
        let preferredNames = ["embedding", "embOutput", "output", "var_0"]
        let outputs = model.modelDescription.outputDescriptionsByName
        for name in preferredNames where outputs[name] != nil {
            return name
        }
        for (name, description) in outputs where description.multiArrayConstraint != nil {
            return name
        }
        return "embedding"
    }

    nonisolated private static func extractEmbedding(from output: MLFeatureProvider,
                                                     featureName: String) -> [Float]? {
        guard let multiArray = batchOutputMultiArray(from: output, preferring: featureName) else {
            return nil
        }
        var vector = floats(from: multiArray)
        VectorCodec.normalizeInPlace(&vector)
        return vector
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

        case .double:
            let pointer = multiArray.dataPointer.bindMemory(to: Double.self, capacity: count)
            vDSP_vdpsp(pointer, 1, &result, 1, vDSP_Length(count))

        case .float16:
            let pointer = multiArray.dataPointer.bindMemory(to: Float16.self, capacity: count)
            for index in 0..<count { result[index] = Float(pointer[index]) }

        default:
            for index in 0..<count { result[index] = multiArray[index].floatValue }
        }
        return result
    }

    // MARK: Functions

    func prepare(mode: IndexingComputeMode) async throws {
        // A GPU stand-in satisfies its mode: reloading it would throw away the copy that serves the foreground while
        // the Neural Engine version compiles.
        if isImageModelLoaded, imageComputeMode == mode {
            return
        }

        let generation = imagePreparationGeneration
        try await CoreMLModelLoader.withExclusivePreparation { @EmbeddingActor access in
            if self.isImageModelLoaded, self.imageComputeMode == mode {
                return
            }
            if self.isImageModelLoaded {
                self.releaseImageModel()
            }

            let modelName = self.descriptor.imageBatchModelName
            let fasterCompile = CoreMLModelConfiguration.appliesFasterCompile(to: mode.mlComputeUnits)
            let plan = ImageModelLoadPlan.make(
                for: mode,
                neuralEngineCompiled: self.compileMarker.isCompiled(model: modelName, mode: mode, fasterCompile: fasterCompile),
                gpuFirstEnabled: Self.gpuFirstEnabled,
            )
            let loadMode = plan == .gpuStandIn ? IndexingComputeMode.cpuAndGPU : mode

            let loadStartedAt = ContinuousClock.now
            log.info("LocalSearch: image model load started", context: [
                "mode": "\(mode)",
                "plan": "\(plan)",
            ])
            let (loaded, compiledFaster) = try await CoreMLModelConfiguration.loadNotingCompile(
                computeUnits: loadMode.mlComputeUnits,
                fasterCompile: plan == .gpuStandIn ? false : fasterCompile,
            ) {
                try await access.load(name: modelName, configuration: $0)
            }
            log.info("LocalSearch: image model load finished", context: [
                "mode": "\(mode)",
                "plan": "\(plan)",
                "ms": "\(Int(loadStartedAt.duration(to: .now) / .milliseconds(1)))",
            ])
            if plan == .direct {
                self.compileMarker.markCompiled(model: modelName, mode: mode, fasterCompile: compiledFaster)
            }
            // A finished load is kept even when the caller was cancelled meanwhile (a resign-active cancels the
            // foreground run): the next pass would otherwise pay the whole load again. One that a deliberate unload
            // overtook is dropped: after a sign-out or a model change it must not come back.
            guard self.imagePreparationGeneration == generation else {
                throw CancellationError()
            }
            try self.install(loaded, mode: mode, isStandIn: plan == .gpuStandIn)
            if plan == .gpuStandIn {
                self.startNeuralEngineUpgrade(mode: mode)
            }
            try Task.checkCancellation()
        }
    }

    /// Waits for a background Neural Engine compile started by a GPU stand-in, if one is running.
    func waitForNeuralEngineUpgrade() async {
        await neuralEngineUpgradeTask?.value
    }

    func prepareTextSearch(mode: IndexingComputeMode = .foreground) async throws {
        try await prepareText(mode: mode)
    }

    /// Ensures the text model's single-flight load and first-run specialization
    /// have completed. The model is not published as ready before both finish.
    func prewarmTextSearch(mode: IndexingComputeMode = .foreground) async throws {
        try await prepareText(mode: mode)
    }

    #if DEBUG
    /// DEBUG: prepares the text-query encoder under each compute-unit mode and
    /// measures load + first (cold) + second (warm) prediction, so the cost can
    /// be compared side by side in one run. Unloads the text model between
    /// modes to force a fresh load each time. The tokenizer is built once up
    /// front so it does not skew per-mode load timing. Blocking and slow (the
    /// `.all`/ANE pass pays the full specialization), so run deliberately.
    func benchmarkTextPreparation() async -> [TextPrepBenchmarkResult] {
        do {
            try await model.prepareTokenizer()
        } catch {
            log.error("LocalSearch: text preparation benchmark tokenizer failed", context: [
                "error": error.localizedDescription
            ])
            return []
        }

        // GPU (no ANE) first as the non-ANE baseline, then the ANE paths, so a
        // warmed ANE specialization cache can't mask the baseline.
        let plan: [(label: String, mode: IndexingComputeMode)] = [
            ("gpu", .cpuAndGPU),
            ("ane", .foregroundNoGPU),
            ("all", .foreground),
        ]
        var results = [TextPrepBenchmarkResult]()
        for step in plan {
            guard !Task.isCancelled else {
                break
            }
            do {
                let result = try await CoreMLModelLoader.withExclusivePreparation { @EmbeddingActor access in
                    self.unloadTextModel()
                    let textModelName = self.descriptor.textModelName

                    let clock = ContinuousClock()
                    let loadStart = clock.now
                    let loaded = try await CoreMLModelConfiguration.load(computeUnits: step.mode.mlComputeUnits) {
                        try await access.load(name: textModelName, configuration: $0)
                    }
                    try Task.checkCancellation()
                    let inputNames = Array(loaded.modelDescription.inputDescriptionsByName.keys)
                    let outputFeatureName = Self.resolveOutputFeatureName(on: loaded)
                    let loadMs = Self.milliseconds(clock.now - loadStart)

                    let firstStart = clock.now
                    _ = try await self.predictText(
                        "benchmark first query",
                        model: loaded,
                        inputNames: inputNames,
                        outputFeatureName: outputFeatureName,
                    )
                    let firstMs = Self.milliseconds(clock.now - firstStart)

                    let secondStart = clock.now
                    _ = try await self.predictText(
                        "benchmark second query",
                        model: loaded,
                        inputNames: inputNames,
                        outputFeatureName: outputFeatureName,
                    )
                    let secondMs = Self.milliseconds(clock.now - secondStart)

                    return TextPrepBenchmarkResult(
                        label: step.label,
                        computeUnits: step.mode.description,
                        loadMs: loadMs,
                        firstPredictMs: firstMs,
                        secondPredictMs: secondMs,
                    )
                }
                results.append(result)
            } catch is CancellationError {
                break
            } catch {
                log.error("LocalSearch: text preparation benchmark failed", context: [
                    "computeUnits": step.mode.description,
                    "error": error.localizedDescription,
                    "label": step.label,
                ])
                continue
            }
        }
        unloadTextModel()
        return results
    }
    #endif

    func unloadImageModel() {
        imagePreparationGeneration &+= 1
        releaseImageModel()
    }

    /// Tells a GPU stand-in what happened to the app. Its mode stays loaded whatever becomes of the copy.
    func standInHeard(_ event: GPUStandIn.Event) {
        guard let before = standIn else {
            return
        }
        if event == .enteredForeground {
            foregroundReturns &+= 1
        }
        let after = before.after(event)
        guard after != before else {
            return
        }
        log.info("LocalSearch: image model GPU stand-in \(after)")
        // A copy that stops serving after its compile failed leaves nothing to wait for: the next load starts over.
        if after.batch(compiling: isCompilingStandInsMode) == .fails {
            releaseImageModel()
            return
        }
        standIn = after
        if after == .released {
            imageModel = nil
        }
    }

    /// Whether this install has compiled the image model for `mode`'s Neural Engine load, so loading it again is quick.
    func isImageModelCompiled(mode: IndexingComputeMode) -> Bool {
        let fasterCompile = CoreMLModelConfiguration.appliesFasterCompile(to: mode.mlComputeUnits)
        return compileMarker.isCompiled(model: descriptor.imageBatchModelName, mode: mode, fasterCompile: fasterCompile)
    }

    func unloadTextModel() {
        textPreparationGeneration &+= 1
        textModel = nil
        textComputeMode = nil
        model.releaseTextResources()
        textEmbeddingCache.removeAll(keepingCapacity: false)
        textEmbeddingCacheOrder.removeAll(keepingCapacity: false)
    }

    func embed(text: [String], mode: IndexingComputeMode) async throws -> [[Float]] {
        try await prepareText(mode: mode)
        guard let textModel else {
            throw EmbedderError.modelResourcesMissing
        }

        var embeddings = [[Float]]()
        embeddings.reserveCapacity(text.count)
        for t in text {
            embeddings.append(try await embedPreparedText(t, model: textModel))
        }
        return embeddings
    }

    func prepareImageBatch(_ images: [PlatformImage]) async throws -> ImageBatchInput {
        guard let batchSize = imageBatchSize else {
            throw EmbedderError.modelResourcesMissing
        }
        let multiArray = try imageInputPool?.checkoutBuffer() ?? Self.makeImageBatchBuffer(
            batchSize: batchSize,
            imageSize: descriptor.imageSize,
        )
        let packState = signposter.beginInterval(
            "pack",
            id: signposter.makeSignpostID(),
            "count=\(images.count)",
        )
        do {
            let batchInput = try await model.makeImageBatchInput(
                images: images,
                context: ImageBatchInputContext(
                    inputName: imageInputName,
                    batchSize: batchSize,
                    multiArray: multiArray,
                ),
            )
            signposter.endInterval("pack", packState)
            return batchInput
        } catch {
            signposter.endInterval("pack", packState)
            imageInputPool?.returnBuffer(multiArray)
            throw error
        }
    }

    func runImageBatchPrediction(_ input: ImageBatchInput) async throws -> [[Float]?] {
        let pool = imageInputPool
        let imageModel: MLModel
        do {
            imageModel = try await servingImageModel()
        } catch {
            pool?.returnBuffer(input.multiArray)
            throw error
        }
        let outputFeatureName = imageOutputFeatureName
        let predictState = signposter.beginInterval(
            "ane.predict",
            id: signposter.makeSignpostID(),
            "count=\(input.realCount)",
        )
        do {
            let embeddings = try await inferenceScheduler.run(priority: .background) {
                try await Self.runBatchPrediction(
                    input,
                    model: imageModel,
                    outputFeatureName: outputFeatureName,
                )
            }
            signposter.endInterval("ane.predict", predictState)
            pool?.returnBuffer(input.multiArray)
            return embeddings
        } catch {
            signposter.endInterval("ane.predict", predictState)
            pool?.returnBuffer(input.multiArray)
            throw error
        }
    }

    func embed(image: [PlatformImage]) async throws -> [[Float]?] {
        let servedByStandIn = isImageModelStandIn
        let returnsBefore = foregroundReturns
        do {
            return try await embed(image, on: servingImageModel())
        } catch where servedByStandIn && error.indicatesBackgroundGPUDenial {
            // The app left the foreground with the batch on the GPU: it runs again once a model may take it. A refusal
            // that arrives after the app came back holds nothing.
            if foregroundReturns == returnsBefore {
                standInHeard(.enteredBackground)
            }
            return try await embed(image, on: servingImageModel())
        }
    }

    private func embed(_ images: [PlatformImage], on imageModel: MLModel) async throws -> [[Float]?] {
        guard let batchSize = imageBatchSize else {
            throw EmbedderError.modelResourcesMissing
        }
        return try await Self.embedImageBatch(
            images,
            coreMLModel: imageModel,
            batchSize: batchSize,
            inputName: imageInputName,
            outputFeatureName: imageOutputFeatureName,
            inputPool: imageInputPool,
            inferenceScheduler: inferenceScheduler,
            embeddingModel: model,
        )
    }

    /// A compile past the limit of its turn is taken for one that never returns: nothing waits behind it any longer.
    private var isCompilingStandInsMode: Bool {
        neuralEngineUpgradeTask != nil && neuralEngineUpgradeMode == imageComputeMode
            && neuralEngineUpgradeStart.duration(to: .now) < CoreMLModelPreparationGate.neuralEngineUpgrade.permitLimit
    }

    /// The model a batch runs on: never a GPU copy that is not serving.
    private func servingImageModel() async throws -> MLModel {
        // Polled: a task's value cannot be left when the caller is cancelled, and the compile runs for half a minute.
        while standIn?.batch(compiling: isCompilingStandInsMode) == .waits {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let imageModel, standIn?.batch(compiling: isCompilingStandInsMode) != .fails else {
            // A copy with nothing to wait for is unloaded, so the next load starts over.
            if standIn != nil {
                releaseImageModel()
            }
            throw EmbedderError.modelResourcesMissing
        }
        return imageModel
    }

    private func releaseImageModel() {
        imageModel = nil
        imageInputPool = nil
        imageComputeMode = nil
        imageBatchSize = nil
        standIn = nil
    }

    private func install(_ loaded: MLModel, mode: IndexingComputeMode, isStandIn: Bool) throws {
        guard let resolvedBatchSize = Self.batchSize(from: loaded) else {
            throw EmbedderError.modelResourcesMissing
        }
        imageModel = loaded
        imageBatchSize = resolvedBatchSize
        imageInputPool = MLMultiArrayPool(
            shape: [
                NSNumber(value: resolvedBatchSize),
                NSNumber(value: 3),
                NSNumber(value: descriptor.imageSize),
                NSNumber(value: descriptor.imageSize),
            ],
            dataType: .float32,
            maxRetainedBuffers: IndexingQueue.maxRetainedImageBatchBuffers,
        )
        imageInputName = Self.resolveImageInputName(on: loaded, preferring: model.imageInputPreferredSubstrings)
        imageOutputFeatureName = Self.resolveOutputFeatureName(on: loaded)
        imageComputeMode = mode
        standIn = isStandIn ? .serving : nil
    }

    /// Compiles `mode` for the Neural Engine at background priority on its own permit, then replaces the GPU stand-in
    /// between batches. A batch already running keeps the model it started with, and the input buffers stay, so
    /// nothing in flight is dropped or repeated. When the stand-in is gone by then (a mode change, an unload, the
    /// engine itself), the compile is still remembered, so the next load of that mode is direct. A stand-in loaded
    /// while a compile of its mode is under way is replaced by that one.
    private func startNeuralEngineUpgrade(mode: IndexingComputeMode) {
        if neuralEngineUpgradeTask != nil, neuralEngineUpgradeMode == mode {
            return
        }
        let modelName = descriptor.imageBatchModelName
        let compileMarker = compileMarker
        neuralEngineUpgradeMode = mode
        neuralEngineUpgradeStart = .now
        neuralEngineUpgradeTask = Task(priority: .background) { @EmbeddingActor [weak self] in
            defer {
                if let self, self.neuralEngineUpgradeMode == mode {
                    self.neuralEngineUpgradeTask = nil
                    self.neuralEngineUpgradeMode = nil
                }
            }
            let startedAt = ContinuousClock.now
            let fasterCompile = CoreMLModelConfiguration.appliesFasterCompile(to: mode.mlComputeUnits)
            let loaded: MLModel
            let compiledFaster: Bool
            do {
                (loaded, compiledFaster) = try await CoreMLModelLoader
                    .withExclusivePreparation(lane: .neuralEngineUpgrade) { access in
                        try await CoreMLModelConfiguration.loadNotingCompile(
                            computeUnits: mode.mlComputeUnits,
                            fasterCompile: fasterCompile,
                        ) {
                            try await access.load(name: modelName, configuration: $0)
                        }
                    }
            } catch {
                log.warning("LocalSearch: image model Neural Engine compile failed", context: [
                    "mode": "\(mode)",
                    "error": error.localizedDescription,
                ])
                // A copy that is not serving has nothing left to wait for: the next load starts over.
                if let self, let standIn = self.standIn, standIn != .serving, self.imageComputeMode == mode {
                    self.releaseImageModel()
                }
                return
            }
            let milliseconds = Int(startedAt.duration(to: .now) / .milliseconds(1))
            compileMarker.markCompiled(model: modelName, mode: mode, fasterCompile: compiledFaster)
            guard let self else {
                return
            }
            let swaps = ImageModelLoadPlan.canSwap(
                upgradeMode: mode,
                currentMode: imageComputeMode,
                currentIsStandIn: isImageModelStandIn,
                currentBatchSize: imageBatchSize,
                upgradeBatchSize: Self.batchSize(from: loaded),
            )
            if swaps {
                imageModel = loaded
                standIn = nil
            }
            log.info("LocalSearch: image model Neural Engine compile finished", context: [
                "mode": "\(mode)",
                "ms": "\(milliseconds)",
                "swapped": "\(swaps)",
            ])
        }
    }

    /// Loads the text model on `mode`. A model loaded on other compute units is replaced, so a query made while the
    /// app is in the background gets a CPU model instead of failing on the GPU.
    private func prepareText(mode: IndexingComputeMode = .foreground) async throws {
        if textModel != nil, textComputeMode == mode {
            return
        }
        if textModel != nil {
            log.info("LocalSearch: text model reloading", context: [
                "from": "\(textComputeMode.map(\.description) ?? "nil")",
                "to": mode.description,
            ])
            unloadTextModel()
        }
        try await loadTextResources(mode: mode)
    }

    private func loadTextResources(mode: IndexingComputeMode) async throws {
        guard textModel == nil else {
            return
        }
        let preparationGeneration = textPreparationGeneration
        let lane: CoreMLModelLoader.Lane =
            switch mode {
            case .cpuAndGPU, .cpuOnly: .textQuery
            case .foreground, .foregroundNoGPU, .background: .shared
            }

        try await CoreMLModelLoader.withExclusivePreparation(lane: lane) { @EmbeddingActor access in
            guard self.textModel == nil else {
                return
            }
            try self.checkTextPreparationIsCurrent(preparationGeneration)

            let textModelName = self.descriptor.textModelName

            let loadState = signposter.beginInterval(
                "text.load",
                id: signposter.makeSignpostID(),
                "mode=\(mode)",
            )
            let clock = ContinuousClock()
            let prepareStart = clock.now
            let loaded: MLModel
            do {
                loaded = try await CoreMLModelConfiguration.load(computeUnits: mode.mlComputeUnits) {
                    try await access.load(name: textModelName, configuration: $0)
                }
            } catch {
                signposter.endInterval("text.load", loadState)
                throw error
            }
            let loadDuration = clock.now - prepareStart
            signposter.endInterval("text.load", loadState)
            try self.checkTextPreparationIsCurrent(preparationGeneration)
            try await self.model.prepareTokenizer()
            try self.checkTextPreparationIsCurrent(preparationGeneration)
            let inputNames = Array(loaded.modelDescription.inputDescriptionsByName.keys)
            let outputFeatureName = Self.resolveOutputFeatureName(on: loaded)

            // Core ML can defer device specialization until the first
            // prediction. Keep that transient work in the same cancellable
            // preparation task and do not publish the model before it finishes.
            let warmupState = signposter.beginInterval(
                "text.warmup",
                id: signposter.makeSignpostID(),
                "mode=\(mode)",
            )
            let warmupMs: Int
            let warmupSecondMs: Int
            do {
                let warmupStart = clock.now
                _ = try await self.predictText(
                    Self.textWarmupQuery,
                    model: loaded,
                    inputNames: inputNames,
                    outputFeatureName: outputFeatureName,
                )
                try self.checkTextPreparationIsCurrent(preparationGeneration)
                warmupMs = Self.milliseconds(clock.now - warmupStart)
                #if DEBUG
                let secondWarmupStart = clock.now
                _ = try await self.predictText(
                    "warm up query",
                    model: loaded,
                    inputNames: inputNames,
                    outputFeatureName: outputFeatureName,
                )
                try self.checkTextPreparationIsCurrent(preparationGeneration)
                warmupSecondMs = Self.milliseconds(clock.now - secondWarmupStart)
                #else
                warmupSecondMs = 0
                #endif
                signposter.endInterval("text.warmup", warmupState)
            } catch {
                signposter.endInterval("text.warmup", warmupState)
                throw error
            }

            try self.checkTextPreparationIsCurrent(preparationGeneration)
            self.textModel = loaded
            self.textComputeMode = mode
            self.textOutputFeatureName = outputFeatureName
            self.textInputNames = inputNames
            let loadMs = Self.milliseconds(loadDuration)
            let prepareMs = Self.milliseconds(clock.now - prepareStart)
            log.info("LocalSearch: text search model loaded", context: [
                "loadMs": "\(loadMs)",
                "prepareMs": "\(prepareMs)",
                "warmupMs": "\(warmupMs)",
                "warmupSecondMs": "\(warmupSecondMs)",
                "computeUnits": mode.description,
            ])
            #if DEBUG
            TextModelPrepStatsCenter.shared.recordTextModelLoad(
                loadMs: loadMs,
                prepareMs: prepareMs,
                computeUnits: mode.description,
            )
            TextModelPrepStatsCenter.shared.recordTextModelWarmup(
                warmupMs: warmupMs,
                warmupSecondMs: warmupSecondMs,
                computeUnits: mode.description,
            )
            #endif
        }
    }

    private func checkTextPreparationIsCurrent(_ generation: UInt) throws {
        try Task.checkCancellation()
        guard textPreparationGeneration == generation else {
            throw CancellationError()
        }
    }

    private func embedPreparedText(_ text: String,
                                   model textModel: MLModel) async throws -> [Float] {
        try Task.checkCancellation()
        if let cached = textEmbeddingCache[text] {
            return cached
        }

        let embedding = try await predictText(
            text,
            model: textModel,
            inputNames: textInputNames,
            outputFeatureName: textOutputFeatureName,
        )
        try Task.checkCancellation()
        guard self.textModel === textModel else {
            throw CancellationError()
        }
        rememberTextEmbedding(embedding, for: text)
        return embedding
    }

    private func predictText(_ text: String,
                             model textModel: MLModel,
                             inputNames: [String],
                             outputFeatureName: String) async throws -> [Float] {
        try Task.checkCancellation()

        let textInputArray = try textInputPool.checkoutBuffer()
        let attentionMaskArray = try textAttentionMaskPool.checkoutBuffer()
        defer {
            textInputPool.returnBuffer(textInputArray)
            textAttentionMaskPool.returnBuffer(attentionMaskArray)
        }

        let input = try await model.makeTextInput(
            text: text,
            context: TextInputContext(
                inputNames: inputNames,
                textInputArray: textInputArray,
                attentionMaskArray: attentionMaskArray,
            ),
        )
        try Task.checkCancellation()

        let extracted = try await inferenceScheduler.run(priority: .interactive) {
            let output = try await textModel.prediction(from: input)
            return Self.extractEmbedding(from: output, featureName: outputFeatureName)
        }
        try Task.checkCancellation()
        guard let embedding = extracted else {
            throw SearchError.embeddingUnavailable
        }
        return embedding
    }

    private func rememberTextEmbedding(_ embedding: [Float], for text: String) {
        let cacheLimit = 128
        if textEmbeddingCache[text] == nil {
            textEmbeddingCacheOrder.append(text)
        }
        textEmbeddingCache[text] = embedding
        while textEmbeddingCacheOrder.count > cacheLimit {
            let removed = textEmbeddingCacheOrder.removeFirst()
            textEmbeddingCache[removed] = nil
        }
    }
}

// MARK: - Image batch helpers (static, off-actor work)

extension CoreMLEmbeddingEngine {
    nonisolated fileprivate static func embedImageBatch(_ images: [PlatformImage],
                                                        coreMLModel: MLModel,
                                                        batchSize: Int,
                                                        inputName: String,
                                                        outputFeatureName: String,
                                                        inputPool: MLMultiArrayPool?,
                                                        inferenceScheduler: InferenceScheduler,
                                                        embeddingModel: any CoreMLEmbeddingModel) async throws -> [[Float]?] {
        guard !images.isEmpty else {
            return []
        }

        var results = [[Float]?]()
        results.reserveCapacity(images.count)

        var startIndex = images.startIndex
        while startIndex < images.endIndex {
            let endIndex = images.index(
                startIndex,
                offsetBy: batchSize,
                limitedBy: images.endIndex,
            ) ?? images.endIndex
            let chunk = Array(images[startIndex..<endIndex])
            let multiArray = try inputPool?.checkoutBuffer() ?? makeImageBatchBuffer(
                batchSize: batchSize,
                imageSize: embeddingModel.descriptor.imageSize,
            )
            defer { inputPool?.returnBuffer(multiArray) }

            let packState = signposter.beginInterval(
                "pack",
                id: signposter.makeSignpostID(),
                "count=\(chunk.count)",
            )
            let batchInput = try await embeddingModel.makeImageBatchInput(
                images: chunk,
                context: ImageBatchInputContext(
                    inputName: inputName,
                    batchSize: batchSize,
                    multiArray: multiArray,
                ),
            )
            signposter.endInterval("pack", packState)

            let predictState = signposter.beginInterval(
                "ane.predict",
                id: signposter.makeSignpostID(),
                "count=\(chunk.count)",
            )
            let embeddings = try await inferenceScheduler.run(priority: .background) {
                try await runBatchPrediction(
                    batchInput,
                    model: coreMLModel,
                    outputFeatureName: outputFeatureName,
                )
            }
            signposter.endInterval("ane.predict", predictState)
            results.append(contentsOf: embeddings)
            startIndex = endIndex
        }

        return results
    }

    nonisolated fileprivate static func runBatchPrediction(_ input: ImageBatchInput,
                                                           model: MLModel,
                                                           outputFeatureName: String) async throws -> [[Float]?] {
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            input.inputName: MLFeatureValue(multiArray: input.multiArray)
        ])
        let output = try await model.prediction(from: provider)
        return Array(extractBatchEmbeddings(
            from: output,
            batchSize: input.fixedBatchSize,
            featureName: outputFeatureName,
        ).prefix(input.realCount))
    }

    nonisolated fileprivate static func makeImageBatchBuffer(batchSize: Int, imageSize: Int) throws -> MLMultiArray {
        try MLMultiArray(
            shape: [
                NSNumber(value: batchSize),
                NSNumber(value: 3),
                NSNumber(value: imageSize),
                NSNumber(value: imageSize),
            ],
            dataType: .float32,
        )
    }

    nonisolated fileprivate static func extractBatchEmbeddings(from output: MLFeatureProvider,
                                                               batchSize: Int,
                                                               featureName: String) -> [[Float]?] {
        guard let multiArray = batchOutputMultiArray(from: output, preferring: featureName), batchSize > 0 else {
            return Array(repeating: nil, count: batchSize)
        }
        let dimension = multiArray.count / batchSize
        guard dimension > 0 else {
            return Array(repeating: nil, count: batchSize)
        }

        var embeddings = [[Float]?]()
        embeddings.reserveCapacity(batchSize)

        switch multiArray.dataType {
        case .float32:
            let base = multiArray.dataPointer.bindMemory(to: Float.self, capacity: batchSize * dimension)
            for index in 0..<batchSize {
                embeddings.append(makeNormalizedVector(
                    copying: base.advanced(by: index * dimension),
                    dimension: dimension,
                ))
            }

        case .float16:
            let base = multiArray.dataPointer.bindMemory(to: Float16.self, capacity: batchSize * dimension)
            for index in 0..<batchSize {
                let source = base.advanced(by: index * dimension)
                var vector = [Float](repeating: 0, count: dimension)
                for i in 0..<dimension { vector[i] = Float(source[i]) }
                VectorCodec.normalizeInPlace(&vector)
                embeddings.append(vector)
            }

        case .double:
            let base = multiArray.dataPointer.bindMemory(to: Double.self, capacity: batchSize * dimension)
            for index in 0..<batchSize {
                let source = base.advanced(by: index * dimension)
                var vector = [Float](repeating: 0, count: dimension)
                vDSP_vdpsp(source, 1, &vector, 1, vDSP_Length(dimension))
                VectorCodec.normalizeInPlace(&vector)
                embeddings.append(vector)
            }

        default:
            for index in 0..<batchSize {
                let start = index * dimension
                var vector = [Float](repeating: 0, count: dimension)
                for i in 0..<dimension { vector[i] = multiArray[start + i].floatValue }
                VectorCodec.normalizeInPlace(&vector)
                embeddings.append(vector)
            }
        }
        return embeddings
    }

    nonisolated private static func batchOutputMultiArray(from output: MLFeatureProvider,
                                                          preferring featureName: String) -> MLMultiArray? {
        if let preferred = output.featureValue(for: featureName)?.multiArrayValue {
            return preferred
        }
        for name in output.featureNames {
            if let value = output.featureValue(for: name)?.multiArrayValue {
                return value
            }
        }
        return nil
    }

    nonisolated private static func makeNormalizedVector(copying source: UnsafePointer<Float>,
                                                         dimension: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: dimension)
        vector.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.update(from: source, count: dimension)
        }
        VectorCodec.normalizeInPlace(&vector)
        return vector
    }
}
