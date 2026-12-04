@_spi(PoolCLI) import IndexingPipelineKit

extension PoolConfig {
    /// Every model the process loads from now on takes this config's setting, unless a config said `false` first.
    func applyNeuralEngineCompile(to compileSwitch: CoreMLModelConfiguration.Switch = CoreMLModelConfiguration.processSwitch) {
        compileSwitch.request(fasterNeuralEngineCompile)
    }
}
