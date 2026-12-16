import Foundation
import Synchronization

/// Serializes Core ML model loading and explicit first-run warm-ups across
/// SearchEngineKit. Actor isolation alone is reentrant at `await`, so it cannot prevent
/// multiple expensive Core ML compiler paths from running at once. Ordinary
/// inference remains outside this gate.
nonisolated final class CoreMLModelPreparationGate: Sendable {

    // MARK: Types

    private enum Request: Sendable {
        case cancelled
        case waiting(CheckedContinuation<Void, Never>)
        case granted
        case consumed(Bool)
    }

    private struct State: Sendable {
        var isOccupied = false
        var requestOrder = [UUID]()
        var requests = [UUID: Request]()
    }

    // MARK: Static Properties

    static let shared = CoreMLModelPreparationGate()
    /// Text-query encoder loads only (GPU or CPU, never the Neural Engine). See `CoreMLModelLoader.Lane`.
    static let textQuery = CoreMLModelPreparationGate()
    /// The image model's background Neural Engine compile, while a GPU copy serves the foreground. See
    /// `CoreMLModelLoader.Lane.neuralEngineUpgrade`.
    static let neuralEngineUpgrade = CoreMLModelPreparationGate()

    // MARK: Properties

    /// How long one preparation keeps the others waiting, counted while the process runs. A Core ML load cannot be
    /// cancelled, and one that never returns would otherwise hold its permit for the life of the process; past the
    /// limit the next preparation runs beside it. Twice the longest compile on record, 330 s on an iPhone Air.
    let permitLimit: Duration

    private let state = Mutex(State())

    // MARK: Lifecycle

    init(permitLimit: Duration = .seconds(660)) {
        self.permitLimit = permitLimit
    }

    // MARK: Functions

    @concurrent
    func withPermit<Value: Sendable>(@_inheritActorContext operation: @escaping @isolated(any) @Sendable () async throws
        -> Value) async throws -> Value {
        guard await acquire() else {
            throw CancellationError()
        }
        // Given up once: by the operation's end, or by the limit when it has not ended by then.
        let givenUp = Atomic(false)
        let giveUp = { @Sendable in
            if !givenUp.exchange(true, ordering: .acquiringAndReleasing) {
                self.release()
            }
        }
        let limit = Task { [permitLimit] in
            guard (try? await Task.sleep(for: permitLimit, clock: .suspending)) != nil else {
                return
            }
            giveUp()
        }
        defer {
            limit.cancel()
            giveUp()
        }

        try Task.checkCancellation()
        return try await operation()
    }

    @concurrent
    private func acquire() async -> Bool {
        let requestID = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldResume = state.withLock { state in
                    if case .cancelled = state.requests[requestID] {
                        state.requests[requestID] = .consumed(false)
                        return true
                    }
                    if !state.isOccupied {
                        state.isOccupied = true
                        state.requests[requestID] = .granted
                        return true
                    }
                    state.requests[requestID] = .waiting(continuation)
                    state.requestOrder.append(requestID)
                    return false
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            return state.withLock { state in
                switch state.requests[requestID] {
                case .granted:
                    state.requests[requestID] = .consumed(true)
                    return true

                case .consumed(let acquired):
                    return acquired

                case .cancelled, .waiting, nil:
                    state.requests[requestID] = .consumed(false)
                    return false
                }
            }
        } onCancel: {
            cancel(requestID: requestID)
        }

        state.withLock { state in
            state.requests[requestID] = nil
        }
        return acquired
    }

    private func cancel(requestID: UUID) {
        let continuation: CheckedContinuation<Void, Never>? = state.withLock { state in
            switch state.requests[requestID] {
            case nil:
                // Cancellation can arrive immediately after the handler is
                // installed but before the continuation is registered.
                state.requests[requestID] = .cancelled
                return nil

            case .waiting(let continuation):
                state.requests[requestID] = .consumed(false)
                state.requestOrder.removeAll { $0 == requestID }
                return continuation

            case .cancelled, .granted, .consumed:
                return nil
            }
        }
        continuation?.resume()
    }

    private func release() {
        let continuation: CheckedContinuation<Void, Never>? = state.withLock { state in
            while !state.requestOrder.isEmpty {
                let requestID = state.requestOrder.removeFirst()
                guard case .waiting(let continuation) = state.requests[requestID] else {
                    continue
                }
                state.requests[requestID] = .granted
                return continuation
            }
            state.isOccupied = false
            return nil
        }
        continuation?.resume()
    }
}
