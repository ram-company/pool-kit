import Foundation
@_spi(PoolCLI) @testable import PoolKit

extension PoolConfig {
    /// The standard config on a device that never asks a pass to pause, so no test depends on the host's power or heat.
    static func testing(directory: URL) -> PoolConfig {
        var config = PoolConfig.standard(directory: directory)
        config.device = { DeviceConditions(isLowPowerModeEnabled: false, thermalState: .nominal, isCharging: true) }
        return config
    }
}
