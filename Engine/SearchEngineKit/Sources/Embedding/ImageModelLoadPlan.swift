@preconcurrency import CoreML
import Foundation

// MARK: - ImageModelLoadPlan

/// How the image model is loaded for a requested compute mode.
///
/// The first Neural Engine load after an install compiles the model for it: 99.8-330 s on an iPhone Air, against
/// 0.6 s for a CPU + GPU load whose batch costs about the same. So while that compile has not happened yet, a
/// foreground request is served at once by a GPU copy that stands in for the requested mode, and the Neural Engine
/// version compiles in the background and replaces it when ready. The GPU is refused to an app that is not in the
/// foreground, so a background request never gets a GPU stand-in.
enum ImageModelLoadPlan: Equatable, Sendable {
    /// Load the requested mode directly.
    case direct
    /// Load on CPU + GPU now, standing in for the requested mode, and compile the requested mode in the background.
    case gpuStandIn

    // MARK: Static Functions

    static func make(for mode: IndexingComputeMode,
                     neuralEngineCompiled: Bool,
                     gpuFirstEnabled: Bool = true) -> ImageModelLoadPlan {
        guard gpuFirstEnabled, !neuralEngineCompiled else {
            return .direct
        }
        switch mode {
        case .foreground, .foregroundNoGPU:
            return .gpuStandIn
        case .background, .cpuAndGPU, .cpuOnly:
            return .direct
        }
    }

    /// Whether a finished Neural Engine load may replace the stand-in. Each batch holds its own model reference from
    /// the moment it starts, so the swap never drops or repeats a batch in flight; the packed input buffers are
    /// shared, so the batch size must match. An unload leaves no stand-in, so nothing comes back after one; a
    /// stand-in loaded again since is replaced like the first.
    static func canSwap(upgradeMode: IndexingComputeMode,
                        currentMode: IndexingComputeMode?,
                        currentIsStandIn: Bool,
                        currentBatchSize: Int?,
                        upgradeBatchSize: Int?) -> Bool {
        currentIsStandIn
            && currentMode == upgradeMode
            && currentBatchSize != nil
            && currentBatchSize == upgradeBatchSize
    }
}

// MARK: - GPUStandIn

/// The GPU copy of a stand-in, from its load until the Neural Engine version takes its place.
enum GPUStandIn: Equatable, Sendable {
    /// Takes batches.
    case serving
    /// Loaded, but takes no batch: the app is in the background, where iOS refuses the GPU.
    case held
    /// Let go, to give its memory back.
    case released

    enum Event: Sendable {
        case enteredBackground
        case enteredForeground
        case memoryWarning
    }

    /// What a batch asked for now does.
    enum Batch: Equatable, Sendable {
        case runsOnGPU
        /// Until the Neural Engine version takes the copy's place, or the copy serves again.
        case waits
        case fails
    }

    // MARK: Functions

    /// The one transition.
    func after(_ event: Event) -> GPUStandIn {
        switch (self, event) {
        case (_, .memoryWarning), (.released, _): .released
        case (_, .enteredBackground): .released
        case (_, .enteredForeground): self
        }
    }

    /// A released copy has only the compile to wait for; a held one serves again when the app comes back.
    func batch(compiling: Bool) -> Batch {
        switch self {
        case .serving: .runsOnGPU
        case .held: .waits
        case .released: compiling ? .waits : .fails
        }
    }
}

// MARK: - NeuralEngineCompileMarker

/// Remembers, per install and model, which compute units the image model has been loaded on, so a later launch loads
/// the cached Neural Engine version directly (about 200 ms) instead of a GPU stand-in. If iOS evicts its compile cache
/// anyway, the next load is simply slow once.
struct NeuralEngineCompileMarker: Sendable {

    // MARK: Static Properties

    private static let defaultsKey = "pool.localSearch.imageModelCompiledUnits"

    // MARK: Properties

    let installStamp: String

    // MARK: Lifecycle

    init(installStamp: String = NeuralEngineCompileMarker.currentInstallStamp()) {
        self.installStamp = installStamp
    }

    // MARK: Static Functions

    /// Debug builds keep one build number, so an install is told apart by the executable's date too.
    static func currentInstallStamp() -> String {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let installedAt = Bundle.main.executableURL
            .flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            .map { Int($0.timeIntervalSince1970) } ?? 0
        return "\(build)-\(installedAt)"
    }

    // MARK: Functions

    func isCompiled(model: String, mode: IndexingComputeMode, fasterCompile: Bool, defaults: UserDefaults = .standard) -> Bool {
        defaults.stringArray(forKey: Self.defaultsKey)?
            .contains(entry(model: model, mode: mode, fasterCompile: fasterCompile)) == true
    }

    func markCompiled(model: String, mode: IndexingComputeMode, fasterCompile: Bool, defaults: UserDefaults = .standard) {
        let entry = entry(model: model, mode: mode, fasterCompile: fasterCompile)
        // Entries from an older install are dropped: their compile cache is gone with it.
        var entries = (defaults.stringArray(forKey: Self.defaultsKey) ?? []).filter { $0.hasPrefix(installStamp + "|") }
        guard !entries.contains(entry) else {
            return
        }
        entries.append(entry)
        defaults.set(entries, forKey: Self.defaultsKey)
    }

    /// The faster compile is part of what Core ML compiled, so a model compiled without it is not compiled with it.
    private func entry(model: String, mode: IndexingComputeMode, fasterCompile: Bool) -> String {
        let compile = fasterCompile ? "|split" : ""
        return "\(installStamp)|\(model)|\(mode.mlComputeUnits.rawValue)\(compile)"
    }
}
