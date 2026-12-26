import Foundation
import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
import Synchronization
import Testing

@Suite struct IndexLockTests {
    @Test func aSecondIndexerIsRefusedWithTheHoldersPidUntilTheFirstLetsGo() throws {
        let database = temporaryURL("lock")
        var first: IndexLock? = try IndexLock(for: database)
        #expect(throws: IndexError.indexerRunning(pid: getpid())) { try IndexLock(for: database) }
        #expect(IndexLock.holder(for: database) == getpid())
        withExtendedLifetime(first) { }
        first = nil
        #expect(IndexLock.holder(for: database) == nil)
        _ = try IndexLock(for: database)
    }

    @Test func aWaitingAcquireTakesTheLockOnceTheHolderLetsGoAndStopsWhenCancelled() async throws {
        let database = temporaryURL("lock")
        let held = Mutex<IndexLock?>(try IndexLock(for: database))
        let waits = Mutex<[Int32]>([])
        let lock = try await IndexLock.acquire(for: database, waiting: true, retries: 0, onWait: { pid in waits.withLock { $0.append(pid) } }) { wait in
            #expect(wait == .seconds(5))
            held.withLock { $0 = nil }
        }
        #expect(waits.withLock { $0 } == [getpid()])
        await #expect(throws: IndexError.cancelled) {
            try await IndexLock.acquire(for: database, waiting: true, retries: 0, onWait: { _ in }) { _ in throw CancellationError() }
        }
        withExtendedLifetime(lock) { }
    }
}
