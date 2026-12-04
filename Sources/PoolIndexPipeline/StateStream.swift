import Foundation
import Synchronization

/// A value that changes over time and that any number of watchers can follow. Each call to
/// `stream()` returns a new sequence that starts with the current value and then yields every
/// change in order; a slow watcher still sees each one, later.
final class StateStream<Value: Sendable>: Sendable {
    private struct State {
        var value: Value
        var watchers: [UUID: AsyncStream<Value>.Continuation] = [:]
    }

    private let state: Mutex<State>

    init(_ initial: Value) {
        state = Mutex(State(value: initial))
    }

    var value: Value {
        state.withLock { $0.value }
    }

    func send(_ value: Value) {
        // Yielding under the lock keeps every watcher's order the same as the order of sends.
        state.withLock { state in
            state.value = value
            for watcher in state.watchers.values { watcher.yield(value) }
        }
    }

    func stream() -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        state.withLock { state in
            state.watchers[id] = continuation
            continuation.yield(state.value)
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.watchers.removeValue(forKey: id) }
        }
        return stream
    }

    deinit {
        for watcher in state.withLock({ Array($0.watchers.values) }) { watcher.finish() }
    }
}
