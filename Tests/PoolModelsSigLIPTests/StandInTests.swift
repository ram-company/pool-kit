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

    private func plan(_ gpu: SigLIPBackend.GPUUse, appInForeground: Bool, compiled: Bool = false) -> ImageModelLoadPlan {
        .make(for: SigLIPBackend.mode(for: .neuralEngine, gpu: gpu, appInForeground: appInForeground), neuralEngineCompiled: compiled)
    }

    @Test func aPhonesFirstLoadInTheForegroundStartsOnTheGPUAndOneInTheBackgroundNeverDoes() {
        #expect(plan(.standInInForeground, appInForeground: true) == .gpuStandIn)
        #expect(plan(.standInInForeground, appInForeground: false) == .direct)
        // Once compiled, the Neural Engine model loads in well under a second: no stand-in.
        #expect(plan(.standInInForeground, appInForeground: true, compiled: true) == .direct)
        #expect(plan(.never, appInForeground: true) == .direct)
        #expect(plan(.always, appInForeground: false) == .gpuStandIn)
    }

    @Test func aPhoneNeverRunsAnEncoderOnTheGPUItself() {
        #expect(SigLIPBackend(in: URL(filePath: "/nowhere"), gpu: .standInInForeground).encoderOrder == [.neuralEngine])
        for foreground in [true, false] {
            #expect(SigLIPBackend.mode(for: .gpu, gpu: .standInInForeground, appInForeground: foreground) == .cpuOnly)
            #expect(SigLIPBackend.mode(for: .all, gpu: .standInInForeground, appInForeground: foreground) == .background)
        }
    }

    /// The compile behind a stand-in is the one a background load finds: one compile per install, whichever came first.
    @Test func theCompileBehindAStandInCountsForALoadInTheBackground() throws {
        let suite = "StandInTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let marker = NeuralEngineCompileMarker(installStamp: "1-100")
        let foreground = SigLIPBackend.mode(for: .neuralEngine, gpu: .standInInForeground, appInForeground: true)
        let background = SigLIPBackend.mode(for: .neuralEngine, gpu: .standInInForeground, appInForeground: false)
        marker.markCompiled(model: "image", mode: foreground, fasterCompile: false, defaults: defaults)
        #expect(marker.isCompiled(model: "image", mode: background, fasterCompile: false, defaults: defaults))
    }

    /// Seen on an iPhone: the compile had not ended a minute after the app came back, and the pass embedded nothing.
    @Test func aStandInTakesBatchesAgainWhenTheAppComesBackWhileTheCompileStillRuns() {
        let back = GPUStandIn.serving.after(.enteredBackground).after(.enteredForeground)
        #expect(back.batch(compiling: true) == .runsOnGPU)
        // Whatever the compile did meanwhile: one that failed leaves the copy as the only model.
        #expect(back.batch(compiling: false) == .runsOnGPU)
    }

    @Test func noBatchRunsOnTheGPUWhileTheAppIsInTheBackground() {
        for start in [GPUStandIn.serving, .held, .released] {
            let away = start.after(.enteredBackground)
            #expect(away.batch(compiling: true) == .waits)
            #expect(away.after(.enteredBackground).batch(compiling: true) == .waits)
            #expect(away.after(.memoryWarning).batch(compiling: false) != .runsOnGPU)
        }
    }

    @Test func aCopyLetGoForMemoryWaitsForTheCompileAndNeverComesBack() {
        let released = GPUStandIn.serving.after(.memoryWarning)
        #expect(released.batch(compiling: true) == .waits)
        #expect(released.after(.enteredBackground).after(.enteredForeground) == released)
        #expect(GPUStandIn.held.after(.memoryWarning) == released)
    }

    /// A compile that failed, or never returns, leaves a copy that takes no batch with nothing to wait for.
    @Test func aCopyThatTakesNoBatchIsNotWaitedBehindOnceNothingCompiles() {
        #expect(GPUStandIn.released.batch(compiling: false) == .fails)
        #expect(GPUStandIn.held.batch(compiling: false) == .fails)
    }

    @Test func theCompiledModelReplacesOnlyAStandInOfItsModeAndBatchSize() {
        // Whichever load made it: an unload before the stand-in loaded again does not count against it.
        #expect(canSwap())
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
