import Synchronization

/// An unbounded queue many workers pull from: `push` never suspends, `next` waits while the queue
/// is empty and returns nil once it is finished and drained, or when the waiting task is cancelled.
public final class WorkQueue<Element: Sendable>: Sendable {
    private struct State {
        var items: [Element] = []
        var head = 0
        var finished = false
        var waiters: [(id: Int, continuation: CheckedContinuation<Element?, Never>)] = []
        var nextWaiterID = 0
    }

    private let state = Mutex(State())

    public init() { }

    public func push(_ element: Element) {
        let waiter: CheckedContinuation<Element?, Never>? = state.withLock { state in
            guard !state.finished else { return nil }
            if !state.waiters.isEmpty { return state.waiters.removeFirst().continuation }
            state.items.append(element)
            return nil
        }
        waiter?.resume(returning: element)
    }

    public func finish() {
        let waiters = state.withLock { state in
            state.finished = true
            defer { state.waiters.removeAll() }
            return state.waiters.map(\.continuation)
        }
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    public func next() async -> Element? {
        if Task.isCancelled { return nil }
        if let element = takeNow() { return element }
        let id = state.withLock { state in
            defer { state.nextWaiterID += 1 }
            return state.nextWaiterID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Element?? = state.withLock { state in
                    if state.head < state.items.count { return .some(take(&state)) }
                    if state.finished || Task.isCancelled { return .some(nil) }
                    state.waiters.append((id, continuation))
                    return .none
                }
                if case .some(let element) = immediate { continuation.resume(returning: element) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Element?, Never>? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            waiter?.resume(returning: nil)
        }
    }

    private func takeNow() -> Element? {
        state.withLock { state in state.head < state.items.count ? take(&state) : nil }
    }

    private func take(_ state: inout State) -> Element {
        let element = state.items[state.head]
        state.head += 1
        if state.head > 1024, state.head * 2 > state.items.count {
            state.items.removeFirst(state.head)
            state.head = 0
        }
        return element
    }
}
