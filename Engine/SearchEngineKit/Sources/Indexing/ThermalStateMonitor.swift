public import Foundation
import Synchronization

// MARK: - ThermalStateMonitor

/// Tracks the hottest thermal state observed since `markRunStart()`.
public nonisolated final class ThermalStateMonitor: @unchecked Sendable {

    // MARK: Computed Properties

    public var currentState: ProcessInfo.ThermalState {
        currentThermalState()
    }

    public var maxStateSinceMark: ProcessInfo.ThermalState {
        let stored = maxSinceMark.withLock { $0 }
        let current = currentThermalState()
        return current.rawValue > stored.rawValue ? current : stored
    }

    // MARK: Properties

    private let currentThermalState: @Sendable () -> ProcessInfo.ThermalState
    private let maxSinceMark: Mutex<ProcessInfo.ThermalState>
    private let notificationCenter: NotificationCenter
    private var observer: (any NSObjectProtocol)?

    // MARK: Lifecycle

    public init(notificationCenter: NotificationCenter = .default,
                currentThermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = {
                    ProcessInfo.processInfo.thermalState
                }) {
        self.currentThermalState = currentThermalState
        maxSinceMark = Mutex(currentThermalState())
        self.notificationCenter = notificationCenter
        // A block observer with no queue runs on the posting thread, so the state is sampled while the
        // change that was posted still holds; a later sample could miss a short spike.
        observer = notificationCenter.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil,
        ) { [weak self] _ in
            self?.noteThermalStateChanged()
        }
    }

    deinit {
        if let observer {
            notificationCenter.removeObserver(observer)
        }
    }

    // MARK: Functions

    public func markRunStart() {
        let current = currentThermalState()
        maxSinceMark.withLock { $0 = current }
    }

    func noteThermalStateChanged() {
        let current = currentThermalState()
        maxSinceMark.withLock {
            if current.rawValue > $0.rawValue {
                $0 = current
            }
        }
    }
}
