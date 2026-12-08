import Foundation

/// The device's state when a pass decides whether to run, and how much is left to do.
public struct PowerConditions: Sendable, Hashable {
    /// How hot the device is, as the system reports it.
    @frozen public enum Thermal: Int, Sendable, Hashable, Codable, Comparable {
        case nominal, fair, serious, critical

        public static func < (one: Thermal, other: Thermal) -> Bool { one.rawValue < other.rawValue }
    }

    public var isLowPowerModeEnabled: Bool
    public var thermalState: Thermal
    /// On external power: charging, full, or a Mac without a battery.
    public var isCharging: Bool
    /// Photos the index has left to embed.
    public var remaining: Int
    /// Who started the pass.
    public var origin: Origin

    /// Who started a pass.
    public enum Origin: Sendable, Hashable {
        /// The app: `index()` or the first-index helper, as the person waits for it.
        case app
        /// PoolKit itself while the app is open: going on with unfinished work, or bringing the index up to date as the app becomes active.
        case poolKit
        /// A wake the system granted in the background.
        case backgroundWake
    }

    /// A wake the system granted in the background, not a pass the app or PoolKit started with the app open.
    public var isBackgroundWake: Bool { origin == .backgroundWake }

    public init(isLowPowerModeEnabled: Bool, thermalState: Thermal, isCharging: Bool, remaining: Int, origin: Origin) {
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.thermalState = thermalState
        self.isCharging = isCharging
        self.remaining = remaining
        self.origin = origin
    }
}

/// Why indexing is paused. It is written and read as its `code`.
public enum IndexPause: String, Sendable, Hashable, Codable {
    case lowPower = "low_power"
    case heat
    case notCharging = "not_charging"
    /// The app's own rule (`PowerPolicy.custom`) said so.
    case byApp = "by_app"

    /// A stable name for logs and results.
    public var code: String { rawValue }
}

/// What an app's own power rule answers.
@frozen public enum PowerDecision: Sendable, Hashable {
    case run
    case pause
}

/// When indexing may use the device. It is asked before a pass starts, once the library is listed and before
/// each photo a pass loads, so a pass that must pause stops within the batches in flight; search keeps working on what is indexed.
public struct PowerPolicy: Sendable {
    private let rule: @Sendable (PowerConditions) -> IndexPause?
    /// Background wakes wait for the charger.
    public let requiresCharging: Bool

    private init(requiresCharging: Bool, rule: @escaping @Sendable (PowerConditions) -> IndexPause?) {
        self.requiresCharging = requiresCharging
        self.rule = rule
    }

    /// The default: pauses when the device is seriously or critically hot, on the charger too, as Apple
    /// asks apps to stop or defer work at `ProcessInfo.ThermalState.serious`, and in Low Power Mode for
    /// the work PoolKit starts itself. A pass the app starts runs in Low Power Mode: the person is waiting for it.
    public static let pauseOnLowPower = PowerPolicy(requiresCharging: false) { conditions in
        heat(conditions) ?? (conditions.isLowPowerModeEnabled && conditions.origin != .app ? .lowPower : nil)
    }

    /// Runs only on external power, and pauses as `pauseOnLowPower` does there.
    public static let onlyWhileCharging = PowerPolicy(requiresCharging: true) { conditions in
        guard conditions.isCharging else { return .notCharging }
        return pauseOnLowPower.pause(for: conditions)
    }

    /// Never pauses for power or heat; the system still slows the device as it gets hot.
    public static let unrestricted = PowerPolicy(requiresCharging: false) { _ in nil }

    /// The app's own rule. It runs often, on any thread, so keep it quick and free of side effects.
    public static func custom(_ decide: @escaping @Sendable (PowerConditions) -> PowerDecision) -> PowerPolicy {
        PowerPolicy(requiresCharging: false) { decide($0) == .pause ? .byApp : nil }
    }

    /// Why indexing must pause now, or nil when it may run.
    public func pause(for conditions: PowerConditions) -> IndexPause? { rule(conditions) }

    private static func heat(_ conditions: PowerConditions) -> IndexPause? {
        conditions.thermalState >= .serious ? .heat : nil
    }
}
