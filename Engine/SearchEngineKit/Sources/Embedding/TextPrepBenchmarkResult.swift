#if DEBUG
import Foundation

// MARK: - TextPrepBenchmarkResult

/// DEBUG-only result of preparing the text-query encoder under one set of
/// compute units: model-load time plus the first (cold, specialization) and
/// second (warm, steady-state) prediction. Compiled out of release builds.
public struct TextPrepBenchmarkResult: Sendable, Equatable {

    // MARK: Properties

    /// Short label for the compute units, e.g. `gpu` / `ane` / `all`.
    public let label: String
    public let computeUnits: String
    public let loadMs: Int
    public let firstPredictMs: Int
    public let secondPredictMs: Int

    // MARK: Lifecycle

    public init(label: String,
                computeUnits: String,
                loadMs: Int,
                firstPredictMs: Int,
                secondPredictMs: Int) {
        self.label = label
        self.computeUnits = computeUnits
        self.loadMs = loadMs
        self.firstPredictMs = firstPredictMs
        self.secondPredictMs = secondPredictMs
    }
}
#endif
