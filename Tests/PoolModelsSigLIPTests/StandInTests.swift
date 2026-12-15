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
            upgradeMode: .foregroundNoGPU, currentMode: currentMode, currentIsStandIn: currentIsStandIn,
            currentBatchSize: currentBatchSize, upgradeBatchSize: upgradeBatchSize)
    }

    private func plan(_ gpu: SigLIPBackend.GPUUse, appIsActive: Bool, compiled: Bool = false) -> ImageModelLoadPlan {
        .make(for: SigLIPBackend.mode(for: .neuralEngine, gpu: gpu, appIsActive: appIsActive), neuralEngineCompiled: compiled)
    }

    @Test func aPhonesFirstLoadWhileTheAppIsActiveStartsOnTheGPUAndOneInTheBackgroundNeverDoes() {
        #expect(plan(.standInWhileActive, appIsActive: true) == .gpuStandIn)
        #expect(plan(.standInWhileActive, appIsActive: false) == .direct)
        // Once compiled, the Neural Engine model loads in well under a second: no stand-in.
        #expect(plan(.standInWhileActive, appIsActive: true, compiled: true) == .direct)
        #expect(plan(.never, appIsActive: true) == .direct)
        #expect(plan(.always, appIsActive: false) == .gpuStandIn)
    }

    @Test func aPhoneNeverRunsAnEncoderOnTheGPUItself() {
        #expect(SigLIPBackend(in: URL(filePath: "/nowhere"), gpu: .standInWhileActive).encoderOrder == [.neuralEngine])
        for active in [true, false] {
            #expect(SigLIPBackend.mode(for: .gpu, gpu: .standInWhileActive, appIsActive: active) == .cpuOnly)
            #expect(SigLIPBackend.mode(for: .all, gpu: .standInWhileActive, appIsActive: active) == .background)
        }
    }

    /// The compile behind a stand-in is the one a background load finds: one compile per install, whichever came first.
    @Test func theCompileBehindAStandInCountsForALoadInTheBackground() throws {
        let suite = "StandInTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let marker = NeuralEngineCompileMarker(installStamp: "1-100")
        let active = SigLIPBackend.mode(for: .neuralEngine, gpu: .standInWhileActive, appIsActive: true)
        let background = SigLIPBackend.mode(for: .neuralEngine, gpu: .standInWhileActive, appIsActive: false)
        marker.markCompiled(model: "image", mode: active, fasterCompile: false, defaults: defaults)
        #expect(marker.isCompiled(model: "image", mode: background, fasterCompile: false, defaults: defaults))
    }

    /// An unload no longer counts against the stand-in loaded after it: only what is loaded now decides.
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
