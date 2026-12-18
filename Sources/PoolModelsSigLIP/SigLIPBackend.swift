public import CoreGraphics
public import Foundation
@_spi(PoolCLI) public import PoolModels
internal import SearchEmbeddingKit
#if canImport(UIKit)
internal import UIKit
#endif

/// Pool's SigLIP 2 export, through the engine.
final class SigLIPImageEncoder: ImageEncoding {
    let embedder: Embedder
    let batchSize: Int
    private let standInWatch: StandInWatch?

    init(embedder: Embedder, batchSize: Int, standInWatch: StandInWatch? = nil) {
        self.embedder = embedder
        self.batchSize = batchSize
        self.standInWatch = standInWatch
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
    /// When an encoder may run on the GPU.
    public enum GPUUse: Sendable, Hashable {
        /// A second encoder runs on it, and a copy on it stands in for the first while the Neural Engine compiles.
        case always
        /// Only that stand-in, and only while the app is in the foreground: iOS refuses the GPU to an app in the
        /// background. There the copy takes no batch, and takes them again when the app comes back while the Neural
        /// Engine still compiles. The copy is let go when the system asks for memory.
        case standInInForeground
        /// No encoder touches the GPU, not even as a stand-in.
        case never
    }

    let data: URL
    let text: Embedder
    let gpu: GPUUse

    public init(in data: URL, usesGPU: Bool = true) {
        self.init(in: data, gpu: usesGPU ? .always : .never)
    }

    public init(in data: URL, gpu: GPUUse) {
        self.data = data
        self.gpu = gpu
        text = Embedder.siglip2Base(textComputeMode: .cpuOnly)
    }

    public var imageSide: CGFloat { CGFloat(text.imageSize) }

    public var encoderOrder: [ComputeUnits] { gpu == .always ? [.neuralEngine, .gpu] : [.neuralEngine] }

    /// It needs an install of the image model's files alone; `embed(text:)` needs the whole one.
    public func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        try Models.activate(in: data, pins: Models.imageModel())
        return try await loadImageEncoder(units)
    }

    private func loadImageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        try await loadImageEncoder(mode: Self.mode(for: units, gpu: gpu, appInForeground: await Self.appInForeground()))
    }

    private func loadImageEncoder(mode: IndexingComputeMode) async throws(ModelError) -> any ImageEncoding<ModelError> {
        do {
            let embedder = Embedder.siglip2Base()
            let batchSize = try await embedder.prepareForImageIndexing(mode: mode)
            let standsIn = await embedder.isImageModelStandIn
            let watch = gpu == .standInInForeground && standsIn ? await StandInWatch(telling: embedder) : nil
            return SigLIPImageEncoder(embedder: embedder, batchSize: batchSize, standInWatch: watch)
        } catch {
            throw .loadFailed(error.localizedDescription)
        }
    }

    /// The first encoder's load, once per install: a Neural Engine compile the pass would otherwise wait for, on a Mac
    /// the compile behind the GPU stand-in. The same load as the pass's, so Core ML compiles it once. It needs
    /// only the image model's files, so it can run while the rest of an install is still on its way.
    public func compileImageEncoder() async throws(ModelError) {
        guard let mode = await compileMode() else { return }
        Models.activateImageModel(in: data)
        let encoder = try await loadImageEncoder(mode: mode)
        await encoder.settle()
        await encoder.unload()
        // Of the mode that loaded, since the app may have come to the foreground; the engine marks only compiles that end well.
        if await !text.isImageModelCompiled(mode: mode) { throw .loadFailed("The model's Neural Engine compile did not finish.") }
    }

    /// Only a Neural Engine load compiles, and only the first after an install: the engine marks each one it finishes.
    /// True from the moment the image model's files are placed, before the install is complete. False while a load
    /// would start on the stand-in of `standInInForeground`: nothing waits for that compile, which runs behind the pass.
    public func needsImageEncoderCompile() async -> Bool { await compileMode() != nil }

    /// The mode the first encoder would load in now, when that load would compile.
    private func compileMode() async -> IndexingComputeMode? {
        let units = encoderOrder.first ?? .neuralEngine
        guard units == .neuralEngine || units == .all, Models.isImageModelPlaced(in: data) else { return nil }
        let mode = Self.mode(for: units, gpu: gpu, appInForeground: await Self.appInForeground())
        if gpu == .standInInForeground, mode == .foregroundNoGPU { return nil }
        return await text.isImageModelCompiled(mode: mode) ? nil : mode
    }

    /// The engine gives a GPU stand-in to its foreground modes alone, so `standInInForeground` asks for one only while
    /// the app is there. Both of its modes load the same Neural Engine model, compiled once.
    static func mode(for units: ComputeUnits, gpu: GPUUse, appInForeground: Bool) -> IndexingComputeMode {
        switch (units, gpu) {
        case (.all, .always): .foreground
        case (.neuralEngine, .always): .foregroundNoGPU
        case (.gpu, .always): .cpuAndGPU
        case (.neuralEngine, .standInInForeground) where appInForeground: .foregroundNoGPU
        case (.all, _), (.neuralEngine, _): .background
        case (.gpu, _), (.cpu, _): .cpuOnly
        }
    }

    /// Inactive counts, as an app is while it launches: iOS refuses the GPU only in the background.
    static func appInForeground() async -> Bool {
        #if canImport(UIKit)
        // An extension has no application to ask, and is never in the foreground.
        guard !Bundle.main.bundlePath.hasSuffix(".appex") else { return false }
        return await MainActor.run { UIApplication.shared.applicationState != .background }
        #else
        // macOS lets any process submit GPU work.
        return true
        #endif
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

/// Tells an encoder's GPU stand-in when the app enters the background, where iOS refuses it the GPU, when it comes
/// back, and when the system asks for memory. It watches for as long as its encoder lives.
final class StandInWatch: @unchecked Sendable {
    // Only ever handed back to `NotificationCenter`, a thread-safe call.
    private let observers: [any NSObjectProtocol]
    private let heard: AsyncStream<Bool?>.Continuation

    init(telling embedder: Embedder) async {
        // One stream, so the embedder hears what happened in the order it happened. Nil is a memory warning.
        let (changes, heard) = AsyncStream.makeStream(of: Bool?.self)
        self.heard = heard
        Task {
            for await inBackground in changes {
                if let inBackground { await embedder.setGPUStandInHeld(inBackground) } else { await embedder.releaseGPUStandIn() }
            }
        }
        #if canImport(UIKit)
        let events: [(Notification.Name, Bool?)] = [
            (UIApplication.didEnterBackgroundNotification, true), (UIApplication.willEnterForegroundNotification, false),
            (UIApplication.didBecomeActiveNotification, false), (UIApplication.didReceiveMemoryWarningNotification, nil),
        ]
        observers = events.map { name, inBackground in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in heard.yield(inBackground) }
        }
        // The app may have left while the stand-in loaded, before anything watched.
        _ = heard.yield(!(await SigLIPBackend.appInForeground()))
        #else
        observers = []
        #endif
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        heard.finish()
    }
}
