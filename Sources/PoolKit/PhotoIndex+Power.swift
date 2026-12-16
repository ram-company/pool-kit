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

    /// Reads the battery state on the main thread unless the last read is recent, so `current()` answers with neither a
    /// guess nor a stale value.
    static func prepare() async {
        await Charging.readIfStale()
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

extension PhotoIndex {
    /// The config's power check for a pass or a text or face job, made once the device has been read.
    func powerCheck(origin: PowerConditions.Origin) async -> @Sendable (_ remaining: Int) -> IndexPause? {
        await DeviceConditions.prepare()
        return config.power.check(device: config.device, every: config.deviceSampling, origin: origin)
    }

    /// Why the config's power setting would pause a pass now with `remaining` photos left, once the device has been read.
    func powerPause(remaining: Int, origin: PowerConditions.Origin) async -> IndexPause? {
        await DeviceConditions.prepare()
        return config.power.pause(for: config.device(), remaining: remaining, origin: origin)
    }
}

extension PowerPolicy {
    /// The check for `IndexOptions.pause` on this device; it asks the device at most every half second.
    @_spi(PoolCLI) public func check(origin: PowerConditions.Origin) -> @Sendable (_ remaining: Int) -> IndexPause? {
        check(device: { DeviceConditions.current() }, every: .milliseconds(500), origin: origin)
    }

    func pause(for device: DeviceConditions, remaining: Int, origin: PowerConditions.Origin) -> IndexPause? {
        pause(for: PowerConditions(
            isLowPowerModeEnabled: device.isLowPowerModeEnabled, thermalState: device.thermalState, isCharging: device.isCharging,
            remaining: remaining, origin: origin))
    }

    /// The check a pass makes before each photo: the device is read at most once `every` interval, the
    /// photos left are the pass's own count each time.
    func check(
        device: @escaping @Sendable () -> DeviceConditions, every interval: Duration, origin: PowerConditions.Origin,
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
            return pause(for: conditions, remaining: remaining, origin: origin)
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

    static func readIfStale() async { }

    static func observe(_ changed: @escaping @Sendable () -> Void) -> (any NSObjectProtocol)? { nil }
    #elseif os(iOS) || os(visionOS)
    /// UIKit's battery state is read on the main thread, so the process starts with no answer.
    private enum Reading {
        case unread
        case read(onPower: Bool, at: ContinuousClock.Instant)

        var onPower: Bool {
            if case .read(let onPower, _) = self { onPower } else { false }
        }

        var isStale: Bool {
            guard case .read(_, let at) = self else { return true }
            return ContinuousClock.now - at > .seconds(5)
        }
    }

    private static let state = Mutex(Reading.unread)

    /// The last answer from the main thread; one older than five seconds asks again for later. Before the first read
    /// it is a guess, `false`: callers that decide on it await `readIfStale()`.
    static var isOnExternalPower: Bool {
        let reading = state.withLock { $0 }
        if reading.isStale { Task { await refresh() } }
        return reading.onPower
    }

    static func readIfStale() async {
        guard state.withLock({ $0.isStale }) else { return }
        await refresh()
    }

    static func refresh() async {
        let onPower = await MainActor.run {
            UIDevice.current.isBatteryMonitoringEnabled = true
            return UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        }
        state.withLock { $0 = .read(onPower: onPower, at: .now) }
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
    static func readIfStale() async { }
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
