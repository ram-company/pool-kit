@testable import PoolPhotoLibrary
import PoolSources
import Synchronization
import Testing

/// A timeout that never passes: the wait ends only when its task is cancelled.
private let never: @Sendable (Duration) async throws -> Void = { _ in
    let (wait, keep) = AsyncStream<Never>.makeStream()
    for await _ in wait { }
    withExtendedLifetime(keep) { }
    throw CancellationError()
}

@Suite(.timeLimit(.minutes(1))) struct FetchBridgeTests {
    @Test func theFirstFinalAnswerIsReturned() async throws {
        let value: Int? = try await PhotoLibrarySource.answer(timeout: .seconds(30), sleep: never) { finish in
            finish(7)
            finish(8)
            return 1
        } cancel: { (_: Int) in }
        #expect(value == 7)
    }

    @Test func runningOutOfTimeThrowsAndCancelsTheRequest() async {
        let cancelled = Mutex<[Int]>([])
        await #expect(throws: LoadTimedOut.self) {
            let _: Int? = try await PhotoLibrarySource.answer(timeout: .seconds(30), sleep: { _ in }) { _ in 42 } cancel: { id in
                cancelled.withLock { $0.append(id) }
            }
        }
        #expect(cancelled.withLock { $0 } == [42])
    }

    @Test func aRequestThatAnswersNothingIsNilNotATimeout() async throws {
        let value: Int? = try await PhotoLibrarySource.answer(timeout: .seconds(30), sleep: never) { finish in
            finish(nil)
            return 1
        } cancel: { (_: Int) in }
        #expect(value == nil)
    }

    @Test(arguments: [7, nil]) func aRequestThatAnsweredIsNotCancelled(answer: Int?) async throws {
        let cancelled = Mutex<[Int]>([])
        // Answered inside the call that starts it, before its id is known, and later from another thread.
        let early: Int? = try await PhotoLibrarySource.answer(timeout: .seconds(30), sleep: never) { finish in
            finish(answer)
            return 1
        } cancel: { id in cancelled.withLock { $0.append(id) } }
        let late: Int? = try await PhotoLibrarySource.answer(timeout: .seconds(30), sleep: never) { finish in
            Task { finish(answer) }
            return 2
        } cancel: { id in cancelled.withLock { $0.append(id) } }
        #expect(early == answer && late == answer)
        #expect(cancelled.withLock { $0 }.isEmpty)
    }

    @Test func aTaskCancelledWhileWaitingCancelsTheRequestOnce() async throws {
        let cancelled = Mutex<[Int]>([])
        let started = AsyncStream<Void>.makeStream()
        let waiting = Task {
            try await PhotoLibrarySource.answer(timeout: .seconds(30), sleep: never) { (_: @escaping @Sendable (Int?) -> Void) in
                started.continuation.yield()
                return 3
            } cancel: { id in cancelled.withLock { $0.append(id) } }
        }
        for await _ in started.stream { break }
        waiting.cancel()
        #expect(try await waiting.value == nil)
        #expect(cancelled.withLock { $0 } == [3])
    }
}
