import Foundation
import Synchronization

/// Coalesces concurrent async work by key: callers for a key with work already
/// in flight await the existing task instead of starting duplicate work.
nonisolated final class KeyedTaskExecutor<
    Key: Hashable & Sendable,
    Success: Sendable,
    Failure: Error,
>: @unchecked Sendable {

    // MARK: Types

    private struct CurrentTask {
        let id: UUID
        let task: Task<Result<Success, Failure>, Never>
    }

    // MARK: Properties

    private let currentTasks = Mutex([Key: CurrentTask]())

    // MARK: Lifecycle

    init() { }

    // MARK: Functions

    @discardableResult
    func run(for key: Key,
             priority: TaskPriority? = nil,
             @_inheritActorContext operation: @escaping @isolated(any) @Sendable () async throws(Failure)
                 -> Success) async throws(Failure) -> Success {
        let current = currentTasks.withLock { currentTasks in
            if let current = currentTasks[key] {
                return current
            }
            let task = Task(priority: priority) { () async -> Result<Success, Failure> in
                do throws(Failure) {
                    return try await .success(operation())
                } catch {
                    return .failure(error)
                }
            }
            let current = CurrentTask(id: UUID(), task: task)
            currentTasks[key] = current
            return current
        }

        defer {
            currentTasks.withLock {
                guard $0[key]?.id == current.id else {
                    return
                }
                $0[key] = nil
            }
        }

        return try await current.task.value.get()
    }

    func cancelTask(for key: Key) {
        let task = currentTasks.withLock { currentTasks in
            defer {
                currentTasks[key] = nil
            }
            return currentTasks[key]?.task
        }
        task?.cancel()
    }

    func cancelAllTasks() {
        let tasks = currentTasks.withLock { currentTasks in
            defer {
                currentTasks.removeAll()
            }
            return currentTasks.values.map(\.task)
        }
        for task in tasks {
            task.cancel()
        }
    }
}
