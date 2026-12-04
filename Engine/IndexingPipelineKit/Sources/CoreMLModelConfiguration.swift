public import CoreML
import Foundation
#if canImport(Metal)
import Metal
#endif
import ObjectiveC
import Synchronization

// MARK: - CoreMLModelConfiguration

/// The one place every Core ML model in this package takes its configuration from, and loads through.
///
/// Core ML caches a compiled model by its configuration's options, so a model loaded through two
/// differently made configurations compiles twice.
@_spi(PoolCLI)
public enum CoreMLModelConfiguration {

    // MARK: Types

    /// Whether the faster compile is on: off until a host asks for it, and off for good once any host turns
    /// it off or a load fails with it.
    public final class Switch: Sendable {

        // MARK: Types

        private struct State {
            var requested = false
            var optedOut = false
            var failed = false
        }

        // MARK: Computed Properties

        public var isOn: Bool {
            state.withLock { $0.requested && !$0.optedOut && !$0.failed }
        }

        // MARK: Properties

        private let state = Mutex(State())

        // MARK: Lifecycle

        public init() { }

        // MARK: Functions

        /// `false` wins for the rest of the process: a later `true` does not undo it.
        public func request(_ on: Bool) {
            state.withLock { state in
                if on {
                    state.requested = true
                } else {
                    state.optedOut = true
                }
            }
        }

        func turnOffAfterFailedLoad() {
            state.withLock { $0.failed = true }
        }
    }

    // MARK: Static Properties

    /// The M6 and A20 Pro have two Neural Engines, and Core ML compiles a model there twice: once for one
    /// engine and once split across both. When on, it compiles only the split program, on one thread,
    /// through a private Core ML option. The gain for this package's models is unmeasured.
    public static let processSwitch = Switch()

    static let compilerOptions = "EnableLowEffortCPAllocation=true,CompilerMultithreading=false,EnableNonbondedNetworks=false,UseExtendedMachoFormat=true"

    /// Kept out of the binary as one literal.
    static let optionsKey = ["e5rt", "Custom", "ANE", "Compiler", "Options"].joined()

    private static let isTwoEngineChip: Bool = {
        #if canImport(Metal) && arch(arm64)
        hasTwoNeuralEngines(gpuName: MTLCreateSystemDefaultDevice()?.name)
        #else
        false
        #endif
    }()

    private static let configurationTakesOptions = takesCompilerOptions(MLModelConfiguration())

    // MARK: Static Functions

    /// Whether a load on `computeUnits` gets the faster compile: part of what a model is compiled with, so
    /// decide it once per load and pass it to `load` and to anything that records the compile.
    public static func appliesFasterCompile(to computeUnits: MLComputeUnits, compileSwitch: Switch = processSwitch) -> Bool {
        appliesFasterCompile(
            computeUnits: computeUnits,
            switchOn: compileSwitch.isOn,
            takesOptions: configurationTakesOptions,
            twoEngineChip: isTwoEngineChip,
        )
    }

    /// A configuration for `computeUnits`, with the private option only when `fasterCompile`.
    public static func make(computeUnits: MLComputeUnits, fasterCompile: Bool) -> MLModelConfiguration {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        if fasterCompile {
            setCompilerOptions(on: configuration)
        }
        return configuration
    }

    /// Loads with a configuration for `computeUnits`. When a load with the faster compile fails, it is tried
    /// once more without it, and the faster compile stays off for the process.
    public static func load<Model>(computeUnits: MLComputeUnits = .all,
                                   fasterCompile: Bool? = nil,
                                   compileSwitch: Switch = processSwitch,
                                   _ body: (sending MLModelConfiguration) async throws -> Model) async rethrows -> Model {
        try await loadNotingCompile(computeUnits: computeUnits, fasterCompile: fasterCompile, compileSwitch: compileSwitch, body)
            .model
    }

    /// `load`, and whether the model that came back was compiled with the faster compile.
    public static func loadNotingCompile<Model>(computeUnits: MLComputeUnits = .all,
                                                fasterCompile: Bool? = nil,
                                                compileSwitch: Switch = processSwitch,
                                                _ body: (sending MLModelConfiguration) async throws -> Model) async rethrows -> (
        model: Model,
        fasterCompile: Bool,
    ) {
        let applies = fasterCompile ?? appliesFasterCompile(to: computeUnits, compileSwitch: compileSwitch)
        return try await withFallback(
            fasterCompile: applies && configurationTakesOptions,
            compileSwitch: compileSwitch,
        ) { faster in
            try await body(make(computeUnits: computeUnits, fasterCompile: faster))
        }
    }

    /// `load` for a synchronous loader.
    public static func load<Model>(computeUnits: MLComputeUnits = .all,
                                   compileSwitch: Switch = processSwitch,
                                   _ body: (MLModelConfiguration) throws -> Model) rethrows -> Model {
        let applies = appliesFasterCompile(to: computeUnits, compileSwitch: compileSwitch)
        return try withFallback(fasterCompile: applies, compileSwitch: compileSwitch) { faster in
            try body(make(computeUnits: computeUnits, fasterCompile: faster))
        }.model
    }

    /// The chip is looked up last: a load that cannot use the Neural Engine never needs Metal.
    static func appliesFasterCompile(computeUnits: MLComputeUnits,
                                     switchOn: Bool,
                                     takesOptions: Bool,
                                     twoEngineChip: @autoclosure () -> Bool) -> Bool {
        (computeUnits == .all || computeUnits == .cpuAndNeuralEngine) && switchOn && takesOptions && twoEngineChip()
    }

    static func withFallback<Model>(fasterCompile: Bool,
                                    compileSwitch: Switch,
                                    _ attempt: (Bool) async throws -> Model) async rethrows
        -> (model: Model, fasterCompile: Bool) {
        guard fasterCompile else {
            return try await (attempt(false), false)
        }
        do {
            return try await (attempt(true), true)
        } catch where !(error is CancellationError) {
            fallBack(after: error, compileSwitch: compileSwitch)
            return try await (attempt(false), false)
        }
    }

    static func withFallback<Model>(fasterCompile: Bool,
                                    compileSwitch: Switch,
                                    _ attempt: (Bool) throws -> Model) rethrows -> (model: Model, fasterCompile: Bool) {
        guard fasterCompile else {
            return try (attempt(false), false)
        }
        do {
            return try (attempt(true), true)
        } catch where !(error is CancellationError) {
            fallBack(after: error, compileSwitch: compileSwitch)
            return try (attempt(false), false)
        }
    }

    /// Matched by GPU name, not Neural Engine core count: Ultra chips report as many cores and are untested.
    static func hasTwoNeuralEngines(gpuName: String?) -> Bool {
        guard let gpuName, !gpuName.contains("Ultra") else {
            return false
        }
        return gpuName == "Apple M6" || gpuName.hasPrefix("Apple M6 ") || gpuName.hasPrefix("Apple A20 Pro")
    }

    /// Whether `object` has the key as a string property, so a system that drops or retypes it loads as
    /// before instead of raising.
    static func takesCompilerOptions(_ object: NSObject) -> Bool {
        let setter = NSSelectorFromString("set" + optionsKey.prefix(1).uppercased() + optionsKey.dropFirst() + ":")
        guard object.responds(to: setter), let property = class_getProperty(type(of: object), optionsKey) else {
            return false
        }
        return isStringProperty(attributes: property_getAttributes(property).map { String(cString: $0) })
    }

    static func isStringProperty(attributes: String?) -> Bool {
        attributes?.hasPrefix("T@\"NSString\"") == true
    }

    /// Sets the options when `object` takes them; whether it set them.
    @discardableResult
    static func setCompilerOptions(on object: NSObject) -> Bool {
        guard takesCompilerOptions(object) else {
            return false
        }
        object.setValue(compilerOptions, forKey: optionsKey)
        return true
    }

    private static func fallBack(after error: any Error, compileSwitch: Switch) {
        compileSwitch.turnOffAfterFailedLoad()
        log.warning("Core ML load failed with the faster Neural Engine compile; loading without it from now on", context: [
            "error": error.localizedDescription
        ])
    }

}
