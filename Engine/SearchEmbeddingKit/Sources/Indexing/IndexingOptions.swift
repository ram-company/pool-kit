@preconcurrency import CoreML
import Foundation

// MARK: - IndexingBudget

/// Bounds one `Index.processPending` pass. Use `.unlimited` to drain
/// the queue, or `.maximumAssetCount(N)` to cap the work in a background task.
public enum IndexingBudget: Equatable, Sendable {
    case unlimited
    case maximumAssetCount(Int)

    package var maximumAssetCount: Int? {
        switch self {
        case .unlimited:
            nil
        case .maximumAssetCount(let count):
            max(0, count)
        }
    }
}

// MARK: - IndexingComputeMode

/// Which compute units the image model is allowed to use for one
/// `Index.processPending` pass.
///
/// iOS denies GPU command-buffer submissions from suspended apps. The
/// compiled SigLIP2 graph has a handful of ops that the Neural Engine
/// can't run natively — CoreML places them on the GPU under
/// `MLComputeUnits.all`, which then fails when the app is in the
/// background. Background passes must opt those layers down to the CPU.
public enum IndexingComputeMode: Sendable {
    /// CPU + Neural Engine + GPU. Fastest. Only safe while the app is
    /// in the foreground.
    case foreground

    /// CPU + Neural Engine only while the app is foregrounded. This avoids
    /// GPU segment specialization when startup latency is more important
    /// than peak batch throughput.
    case foregroundNoGPU

    /// CPU + Neural Engine only — no GPU. Per-batch latency is higher
    /// (GPU-eligible layers fall back to the CPU), but the pipeline can
    /// run inside a `BGProcessingTask` without command-buffer denials.
    case background

    /// CPU + GPU, no Neural Engine. Skips the expensive ANE device
    /// specialization pass that dominates first-load latency — loading a
    /// model on `.cpuAndGPU` is many times faster than on `.all`, and the
    /// cost does not recur per process launch the way an evicted ANE
    /// specialization cache can. Used for the lightweight text-query
    /// encoder, where single-query latency on the GPU is negligible and
    /// avoiding the ANE warm-up is what matters. Foreground-only: GPU
    /// command-buffer submissions are denied while the app is suspended.
    case cpuAndGPU

    /// CPU only. No Neural Engine specialization and no GPU, so it loads
    /// quickly and runs in the background. Used for text queries while the
    /// app is not in the foreground.
    case cpuOnly
}

extension IndexingComputeMode {
    var mlComputeUnits: MLComputeUnits {
        switch self {
        case .foreground: .all
        case .foregroundNoGPU: .cpuAndNeuralEngine
        case .background: .cpuAndNeuralEngine
        case .cpuAndGPU: .cpuAndGPU
        case .cpuOnly: .cpuOnly
        }
    }
}

// MARK: CustomStringConvertible

extension IndexingComputeMode: CustomStringConvertible {
    public var description: String {
        switch self {
        case .foreground: "foreground (.all)"
        case .foregroundNoGPU: "foregroundNoGPU (.cpuAndNeuralEngine)"
        case .background: "background (.cpuAndNeuralEngine)"
        case .cpuAndGPU: "cpuAndGPU (.cpuAndGPU)"
        case .cpuOnly: "cpuOnly (.cpuOnly)"
        }
    }
}

#if DEBUG
extension IndexingComputeMode {
    /// Short names for DEBUG launch arguments: all, ane, gpu, cpu.
    init?(debugName: String) {
        switch debugName.lowercased() {
        case "all": self = .foreground
        case "ane": self = .foregroundNoGPU
        case "gpu": self = .cpuAndGPU
        case "cpu": self = .cpuOnly
        default: return nil
        }
    }
}
#endif
