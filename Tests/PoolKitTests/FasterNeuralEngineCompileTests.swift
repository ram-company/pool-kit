import CoreML
import Foundation
@_spi(PoolCLI) @testable import IndexingPipelineKit
@testable import PoolKit
import Synchronization
import Testing

@Suite struct FasterNeuralEngineCompileTests {
    private struct OptionRejected: Error { }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theStandardSetupTurnsItOnAndAnAppCanTurnItOff() {
        var config = PoolConfig.standard(directory: FileManager.default.temporaryDirectory)
        #expect(config.fasterNeuralEngineCompile)
        config.fasterNeuralEngineCompile = false
        #expect(!config.fasterNeuralEngineCompile)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anAppsOffStaysOffAfterALaterConfigTurnsItOn() {
        let compileSwitch = CoreMLModelConfiguration.Switch()
        var off = PoolConfig.standard(directory: FileManager.default.temporaryDirectory)
        off.fasterNeuralEngineCompile = false
        off.applyNeuralEngineCompile(to: compileSwitch)
        PoolConfig.standard(directory: FileManager.default.temporaryDirectory).applyNeuralEngineCompile(to: compileSwitch)
        #expect(!compileSwitch.isOn)
    }

    @Test func theSwitchIsOffUntilRequestedAndAnOffOrAFailedLoadWins() {
        let requested = CoreMLModelConfiguration.Switch()
        #expect(!requested.isOn)
        requested.request(true)
        #expect(requested.isOn)

        let optedOut = CoreMLModelConfiguration.Switch()
        optedOut.request(true)
        optedOut.request(false)
        optedOut.request(true)
        #expect(!optedOut.isOn)

        let failed = CoreMLModelConfiguration.Switch()
        failed.request(true)
        failed.turnOffAfterFailedLoad()
        failed.request(true)
        #expect(!failed.isOn)
    }

    @Test func onlyNeuralEngineLoadsOnATwoEngineChipThatTakesTheOptionWithTheSwitchOnGetIt() {
        for units in [MLComputeUnits.all, .cpuOnly, .cpuAndGPU, .cpuAndNeuralEngine] {
            for switchOn in [false, true] {
                for takesOptions in [false, true] {
                    for twoEngineChip in [false, true] {
                        let expected = (units == .all || units == .cpuAndNeuralEngine) && switchOn && takesOptions && twoEngineChip
                        let applies = CoreMLModelConfiguration.appliesFasterCompile(
                            computeUnits: units, switchOn: switchOn, takesOptions: takesOptions, twoEngineChip: twoEngineChip)
                        #expect(applies == expected, "\(units.rawValue) \(switchOn) \(takesOptions) \(twoEngineChip)")
                    }
                }
            }
        }
    }

    @Test func aLoadThatCannotUseTheNeuralEngineNeverLooksUpTheChip() {
        for units in [MLComputeUnits.cpuOnly, .cpuAndGPU] {
            _ = CoreMLModelConfiguration.appliesFasterCompile(
                computeUnits: units, switchOn: true, takesOptions: true, twoEngineChip: {
                    Issue.record("looked up the chip")
                    return true
                }())
        }
    }

    @Test func aLoadThatFailsWithTheOptionLoadsAgainWithoutItAndTurnsItOff() async throws {
        let compileSwitch = CoreMLModelConfiguration.Switch()
        compileSwitch.request(true)
        let attempts = Mutex([Bool]())
        let loaded = try await CoreMLModelConfiguration.withFallback(fasterCompile: true, compileSwitch: compileSwitch) { faster in
            attempts.withLock { $0.append(faster) }
            if faster { throw OptionRejected() }
            return 7
        }
        #expect(loaded.model == 7)
        #expect(!loaded.fasterCompile)
        #expect(attempts.withLock { $0 } == [true, false])
        #expect(!compileSwitch.isOn)
    }

    @Test func aFailureWithoutTheOptionOrACancellationIsNotRetried() async {
        let compileSwitch = CoreMLModelConfiguration.Switch()
        compileSwitch.request(true)
        let attempts = Mutex(0)
        await #expect(throws: OptionRejected.self) {
            _ = try await CoreMLModelConfiguration.withFallback(fasterCompile: false, compileSwitch: compileSwitch) { _ -> Int in
                attempts.withLock { $0 += 1 }
                throw OptionRejected()
            }
        }
        await #expect(throws: CancellationError.self) {
            _ = try await CoreMLModelConfiguration.withFallback(fasterCompile: true, compileSwitch: compileSwitch) { _ -> Int in
                attempts.withLock { $0 += 1 }
                throw CancellationError()
            }
        }
        #expect(attempts.withLock { $0 } == 2)
        #expect(compileSwitch.isOn)
    }

    @Test func aRealConfigurationThatCoreMLRejectsIsLoadedAgainWithoutTheOption() async throws {
        guard CoreMLModelConfiguration.setCompilerOptions(on: MLModelConfiguration()) else { return }
        let compileSwitch = CoreMLModelConfiguration.Switch()
        compileSwitch.request(true)
        let units = try await CoreMLModelConfiguration.load(
            computeUnits: .cpuAndNeuralEngine, fasterCompile: true, compileSwitch: compileSwitch
        ) { configuration in
            if configuration.value(forKey: CoreMLModelConfiguration.optionsKey) != nil { throw OptionRejected() }
            return configuration.computeUnits
        }
        #expect(units == .cpuAndNeuralEngine)
        #expect(!compileSwitch.isOn)
    }

    @Test func aSynchronousLoadFallsBackTheSameWay() throws {
        let compileSwitch = CoreMLModelConfiguration.Switch()
        compileSwitch.request(true)
        var attempts = [Bool]()
        let loaded = try CoreMLModelConfiguration.withFallback(fasterCompile: true, compileSwitch: compileSwitch) { faster in
            attempts.append(faster)
            if faster { throw OptionRejected() }
            return 7
        }
        #expect(loaded.model == 7)
        #expect(attempts == [true, false])
        #expect(!compileSwitch.isOn)
    }

    @Test func onlyTheM6AndA20ProMatch() {
        for name in ["Apple M6", "Apple M6 Pro", "Apple M6 Max", "Apple A20 Pro GPU"] {
            #expect(CoreMLModelConfiguration.hasTwoNeuralEngines(gpuName: name), "\(name)")
        }
        for name in ["Apple M5", "Apple M3 Ultra", "Apple M6 Ultra", "Apple M60", "Apple A19 Pro GPU", "Apple A20 GPU", nil] as [String?] {
            #expect(!CoreMLModelConfiguration.hasTwoNeuralEngines(gpuName: name), "\(name ?? "nil")")
        }
    }

    /// On by default, so a system whose configuration has no such key must load as before, not raise.
    @Test func anObjectWithoutTheKeyIsLeftAlone() {
        #expect(!CoreMLModelConfiguration.setCompilerOptions(on: NSObject()))
    }

    @Test func onlyAStringPropertyTakesTheOptions() {
        #expect(CoreMLModelConfiguration.isStringProperty(attributes: "T@\"NSString\",C,N"))
        for attributes in ["T@\"NSNumber\",&,N", "T@\"NSDictionary\",C,N", "Tq,N", "T@,&", nil] as [String?] {
            #expect(!CoreMLModelConfiguration.isStringProperty(attributes: attributes), "\(attributes ?? "nil")")
        }
    }

    @Test func theKeyIsCoreMLsAndATakerGetsTheOptions() {
        #expect(CoreMLModelConfiguration.optionsKey == ["e5rt", "CustomANECompilerOptions"].joined())
        let configuration = MLModelConfiguration()
        guard CoreMLModelConfiguration.setCompilerOptions(on: configuration) else { return }
        #expect(configuration.value(forKey: CoreMLModelConfiguration.optionsKey) as? String == CoreMLModelConfiguration.compilerOptions)
    }

    @Test func aConfigurationKeepsItsComputeUnitsAndGetsTheOptionOnlyWhenAsked() {
        for units in [MLComputeUnits.all, .cpuOnly, .cpuAndGPU, .cpuAndNeuralEngine] {
            let plain = CoreMLModelConfiguration.make(computeUnits: units, fasterCompile: false)
            #expect(plain.computeUnits == units)
            #expect(plain.value(forKey: CoreMLModelConfiguration.optionsKey) == nil)
        }
    }
}
