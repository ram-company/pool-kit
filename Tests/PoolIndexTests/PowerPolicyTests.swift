import Foundation
import PoolIndex
import Testing

struct PowerPolicyTests {
    func conditions(
        lowPower: Bool = false, thermal: PowerConditions.Thermal = .nominal, charging: Bool = false, origin: PowerConditions.Origin = .poolKit,
    ) -> PowerConditions {
        PowerConditions(isLowPowerModeEnabled: lowPower, thermalState: thermal, isCharging: charging, remaining: 10, origin: origin)
    }

    @Test func theDefaultPausesForLowPowerModeAndForSeriousHeatEvenOnTheCharger() {
        let policy = PowerPolicy.pauseOnLowPower
        #expect(policy.pause(for: conditions()) == nil)
        #expect(policy.pause(for: conditions(lowPower: true)) == .lowPower)
        #expect(policy.pause(for: conditions(lowPower: true, charging: true)) == .lowPower)
        #expect(policy.pause(for: conditions(thermal: .fair)) == nil)
        #expect(policy.pause(for: conditions(thermal: .serious)) == .heat)
        // Apple's ProcessInfo.ThermalState.serious: reduce CPU and GPU usage by stopping or deferring work.
        #expect(policy.pause(for: conditions(thermal: .serious, charging: true)) == .heat)
        #expect(policy.pause(for: conditions(thermal: .critical, charging: true)) == .heat)
        // Heat is the more pressing reason when both hold.
        #expect(policy.pause(for: conditions(lowPower: true, thermal: .critical)) == .heat)
        #expect(!policy.requiresCharging)
    }

    /// The person waits for a pass the app starts: Low Power Mode holds back only PoolKit's own work, heat holds back all of it.
    @Test func theDefaultRunsThePassTheAppStartsInLowPowerMode() {
        let policy = PowerPolicy.pauseOnLowPower
        #expect(policy.pause(for: conditions(lowPower: true, origin: .app)) == nil)
        #expect(policy.pause(for: conditions(lowPower: true, origin: .poolKit)) == .lowPower)
        #expect(policy.pause(for: conditions(lowPower: true, origin: .backgroundWake)) == .lowPower)
        #expect(policy.pause(for: conditions(thermal: .serious, origin: .app)) == .heat)
    }

    @Test func onlyWhileChargingWaitsForPowerAndKeepsTheDefaultsRulesOnIt() {
        let policy = PowerPolicy.onlyWhileCharging
        #expect(policy.pause(for: conditions()) == .notCharging)
        #expect(policy.pause(for: conditions(charging: true)) == nil)
        #expect(policy.pause(for: conditions(lowPower: true, charging: true)) == .lowPower)
        #expect(policy.pause(for: conditions(thermal: .critical, charging: true)) == .heat)
        #expect(policy.requiresCharging)
        // The charger holds back the app's pass too; on it, Low Power Mode does not.
        #expect(policy.pause(for: conditions(origin: .app)) == .notCharging)
        #expect(policy.pause(for: conditions(lowPower: true, charging: true, origin: .app)) == nil)
    }

    @Test func alwaysNeverPauses() {
        #expect(PowerPolicy.unrestricted.pause(for: conditions(lowPower: true, thermal: .critical)) == nil)
    }

    @Test func anAppsRuleSeesEveryConditionAndPausesAsItsOwn() {
        let policy = PowerPolicy.custom { $0.isBackgroundWake && !$0.isCharging ? .pause : .run }
        #expect(policy.pause(for: conditions(origin: .backgroundWake)) == .byApp)
        #expect(policy.pause(for: conditions(charging: true, origin: .backgroundWake)) == nil)
        #expect(policy.pause(for: conditions(lowPower: true, thermal: .critical)) == nil)
        #expect(IndexPause.byApp.code == "by_app")
    }

    /// A result printed as JSON names the reason by its code, as logs do.
    @Test func aPauseIsWrittenAndReadAsItsCode() throws {
        let reasons: [IndexPause] = [.lowPower, .heat, .notCharging, .byApp]
        let written = try reasons.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        #expect(written == [#""low_power""#, #""heat""#, #""not_charging""#, #""by_app""#])
        #expect(try reasons.map { try JSONDecoder().decode(IndexPause.self, from: JSONEncoder().encode($0)) } == reasons)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(IndexPause.self, from: Data(#""asleep""#.utf8)) }
    }
}
