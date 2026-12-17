import Foundation
import os

private let signposter = OSSignposter(subsystem: "com.pool.local-search", category: "inference")

// MARK: - InferenceScheduler

@EmbeddingActor
package final class InferenceScheduler {

    // MARK: Types

    enum Priority: Sendable {
        case interactive
        case background
    }

    // MARK: Static Properties

    nonisolated private static let isRunningTests: Bool = ProcessInfo.processInfo
        .environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTest") != nil

    // MARK: Properties

    private(set) var thermalBackoffStats = ThermalBackoffStats(count: 0, totalMs: 0)

    private var isRunning = false
    private var interactiveWaiters = [CheckedContinuation<Void, Never>]()
    private var backgroundWaiters = [CheckedContinuation<Void, Never>]()

    private let thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState
    private let backoffSleep: @Sendable (UInt64) async throws -> Void

    // MARK: Lifecycle

    /// The default thermal-state provider reports `.nominal` under XCTest /
    /// Swift Testing so unit tests never pay the backoff sleep; tests of the
    /// backoff itself inject their own provider and sleep.
    nonisolated init(thermalStateProvider: (@Sendable () -> ProcessInfo.ThermalState)? = nil,
                     backoffSleep: @escaping @Sendable (UInt64) async throws -> Void = {
                         try await Task.sleep(nanoseconds: $0)
                     }) {
        self.thermalStateProvider = thermalStateProvider ?? {
            Self.isRunningTests ? .nominal : ProcessInfo.processInfo.thermalState
        }
        self.backoffSleep = backoffSleep
    }

    // MARK: Static Functions

    nonisolated static func thermalBackoffNanoseconds(for state: ProcessInfo.ThermalState) -> UInt64? {
        switch state {
        case .nominal, .fair:
            nil

        case .serious:
            250_000_000

        case .critical:
            1_000_000_000

        @unknown default:
            nil
        }
    }

    // MARK: Functions

    func run<Value: Sendable>(priority: Priority,
                              _ operation: @Sendable () async throws -> Value) async throws -> Value {
        // Backoff sleeps before acquiring the single inference slot so an
        // interactive query never queues behind a sleeping background batch.
        if priority == .background {
            try await applyThermalBackoff()
        }
        await acquire(priority: priority)
        do {
            try Task.checkCancellation()
            let value = try await operation()
            release()
            return value
        } catch {
            release()
            throw error
        }
    }

    private func applyThermalBackoff() async throws {
        let state = thermalStateProvider()
        guard let nanoseconds = Self.thermalBackoffNanoseconds(for: state) else {
            return
        }
        signposter.emitEvent("thermalBackoff", "state=\(state.rawValue)")
        try await backoffSleep(nanoseconds)
        // Recorded after the sleep so a cancelled backoff never counts time
        // it did not actually spend pausing.
        thermalBackoffStats = thermalBackoffStats.recordingBackoff(milliseconds: Int(nanoseconds / 1_000_000))
    }

    private func acquire(priority: Priority) async {
        guard isRunning else {
            isRunning = true
            return
        }
        await withCheckedContinuation { continuation in
            switch priority {
            case .interactive:
                interactiveWaiters.append(continuation)
            case .background:
                backgroundWaiters.append(continuation)
            }
        }
    }

    private func release() {
        // Interactive waiters drain first so a user-driven query never
        // queues behind a long indexing batch.
        if !interactiveWaiters.isEmpty {
            interactiveWaiters.removeFirst().resume()
            return
        }
        if !backgroundWaiters.isEmpty {
            backgroundWaiters.removeFirst().resume()
            return
        }
        isRunning = false
    }
}
