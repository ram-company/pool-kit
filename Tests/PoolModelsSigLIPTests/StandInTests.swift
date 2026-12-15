import Foundation
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) @testable import PoolModelsSigLIP
@testable import SearchEngineKit
import Testing

/// The GPU copy that serves the first photos while the Neural Engine version compiles.
@Suite struct StandInTests {
    private func canSwap(
        currentMode: IndexingComputeMode? = .foregroundNoGPU, currentIsStandIn: Bool = true, currentBatchSize: Int? = 48,
        upgradeBatchSize: Int? = 48,
    ) -> Bool {
        ImageModelLoadPlan.canSwap(
            upgradeMode: .foregroundNoGPU, upgradeGeneration: 0, currentGeneration: 1, currentMode: currentMode,
            currentIsStandIn: currentIsStandIn, currentBatchSize: currentBatchSize, upgradeBatchSize: upgradeBatchSize)
    }

    @Test func aStandInLoadedAgainAfterAnUnloadIsReplacedByTheCompileAlreadyUnderWay() {
        #expect(canSwap())
    }

    @Test func theCompiledModelReplacesOnlyAStandInOfItsModeAndBatchSize() {
        // Unloaded and not loaded again: the compile is remembered, and nothing comes back.
        #expect(!canSwap(currentMode: nil, currentIsStandIn: false, currentBatchSize: nil))
        // Loaded directly since, or already replaced.
        #expect(!canSwap(currentIsStandIn: false))
        #expect(!canSwap(currentMode: .background, currentIsStandIn: false))
        #expect(!canSwap(currentMode: .foreground))
        // The packed input buffers are shaped for the stand-in's batches.
        #expect(!canSwap(upgradeBatchSize: 8))
        #expect(!canSwap(upgradeBatchSize: nil))
    }
}
