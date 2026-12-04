import Foundation
#if os(macOS)
import IOKit.ps
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
public import PoolIndex
import Synchronization

/// What the device reports about power and heat, without what a pass adds.
@_spi(PoolCLI) public struct DeviceConditions: Sendable, Hashable {
    public var isLowPowerModeEnabled: Bool
    public var thermalState: PowerConditions.Thermal
    public var isCharging: Bool

    public init(isLowPowerModeEnabled: Bool, thermalState: PowerConditions.Thermal, isCharging: Bool) {
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.thermalState = thermalState
        self.isCharging = isCharging
    }

    /// The device now. On iOS and visionOS whether it charges is UIKit's battery state, which PoolKit turns on
    /// battery monitoring for and reads on the main thread, so the value can trail a change by a few seconds.
    public static func current() -> DeviceConditions {
        let info = ProcessInfo.processInfo
        return DeviceConditions(isLowPowerModeEnabled: info.isLowPowerModeEnabled, thermalState: .init(info.thermalState), isCharging: Charging.isOnExternalPower)
    }

    /// Yields each time Low Power Mode, the thermal state or, on iOS and visionOS, the charging state changes, from the
    /// moment it is called until it is dropped.
    static func changes() -> AsyncStream<Void> {
        // The thermal notification is posted only to a process that has read the state.
        _ = ProcessInfo.processInfo.thermalState
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let processInfo = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in continuation.yield() }
        }
        let tokens = (processInfo + [Charging.observe { continuation.yield() }].compactMap { $0 }).map(ObserverToken.init)
        continuation.onTermination = { _ in tokens.forEach { NotificationCenter.default.removeObserver($0.object) } }
        return stream
    }

    /// Reads the battery state on the main thread first, so the first answer of `current()` is not a guess.
    static func prepare() async {
        await Charging.refresh()
    }
}

extension PowerConditions.Thermal {
    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .critical
        }
    }
}

extension PowerPolicy {
    /// The check for `IndexOptions.pause` on this device; it asks the device at most every half second.
    @_spi(PoolCLI) public func check(isBackgroundWake: Bool) -> @Sendable (_ remaining: Int) -> IndexPause? {
        check(device: { DeviceConditions.current() }, every: .milliseconds(500), isBackgroundWake: isBackgroundWake)
    }

    func pause(for device: DeviceConditions, remaining: Int, isBackgroundWake: Bool) -> IndexPause? {
        pause(for: PowerConditions(
            isLowPowerModeEnabled: device.isLowPowerModeEnabled, thermalState: device.thermalState, isCharging: device.isCharging,
            remaining: remaining, isBackgroundWake: isBackgroundWake))
    }

    /// The check a pass makes before each photo: the device is read at most once `every` interval, the
    /// photos left are the pass's own count each time.
    func check(
        device: @escaping @Sendable () -> DeviceConditions, every interval: Duration, isBackgroundWake: Bool,
    ) -> @Sendable (_ remaining: Int) -> IndexPause? {
        let last = Mutex<(at: ContinuousClock.Instant, conditions: DeviceConditions)?>(nil)
        return { [self] remaining in
            let now = ContinuousClock.now
            let conditions: DeviceConditions
            if let cached = last.withLock({ $0 }), now - cached.at < interval {
                conditions = cached.conditions
            } else {
                conditions = device()
                last.withLock { $0 = (now, conditions) }
            }
            return pause(for: conditions, remaining: remaining, isBackgroundWake: isBackgroundWake)
        }
    }
}

/// Whether the device is on external power.
enum Charging {
    #if os(macOS)
    /// A Mac without a battery reports AC power.
    static var isOnExternalPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (type as String) == kIOPMACPowerKey
    }

    static func refresh() async { }

    static func observe(_ changed: @escaping @Sendable () -> Void) -> (any NSObjectProtocol)? { nil }
    #elseif os(iOS) || os(visionOS)
    private static let state = Mutex<(onPower: Bool, at: ContinuousClock.Instant?)>((false, nil))

    /// The last answer from the main thread; one older than five seconds asks again for later.
    static var isOnExternalPower: Bool {
        let (onPower, at) = state.withLock { $0 }
        if at.map({ ContinuousClock.now - $0 > .seconds(5) }) ?? true { Task { await refresh() } }
        return onPower
    }

    static func refresh() async {
        let onPower = await MainActor.run {
            UIDevice.current.isBatteryMonitoringEnabled = true
            return UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        }
        state.withLock { $0 = (onPower, .now) }
    }

    /// Calls `changed` after each battery-state change, once `isOnExternalPower` gives the new state.
    static func observe(_ changed: @escaping @Sendable () -> Void) -> (any NSObjectProtocol)? {
        // UIKit posts the change only while battery monitoring is on, which `refresh` turns on; a change before that is told here.
        Task {
            let before = state.withLock { $0.onPower }
            await refresh()
            if state.withLock({ $0.onPower }) != before { changed() }
        }
        return NotificationCenter.default.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: nil) { _ in
            Task {
                await refresh()
                changed()
            }
        }
    }
    #else
    static var isOnExternalPower: Bool { true }
    static func refresh() async { }
    static func observe(_ changed: @escaping @Sendable () -> Void) -> (any NSObjectProtocol)? { nil }
    #endif
}

/// A notification observer's token, which is only ever handed back to `NotificationCenter`, a thread-safe call.
private final class ObserverToken: @unchecked Sendable {
    let object: any NSObjectProtocol

    init(_ object: any NSObjectProtocol) {
        self.object = object
    }
}
