import PoolIndexPipeline
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct WorkQueueTests {
    @Test func everyItemReachesExactlyOneOfManyWorkers() async {
        let queue = WorkQueue<Int>()
        let seen = Mutex([Int]())
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    while let item = await queue.next() { seen.withLock { $0.append(item) } }
                }
            }
            for item in 0..<5_000 { queue.push(item) }
            queue.finish()
        }
        #expect(seen.withLock { $0.sorted() } == Array(0..<5_000))
    }

    @Test func nextAfterFinishIsNil() async {
        let queue = WorkQueue<Int>()
        async let first = queue.next()
        async let second = queue.next()
        queue.finish()
        #expect(await first == nil)
        #expect(await second == nil)
    }

    @Test func aCancelledWorkerStopsAndLeavesTheItemsForTheNext() async {
        let queue = WorkQueue<Int>()
        queue.push(1)
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await queue.next()
        }
        #expect(await worker.value == nil)
        #expect(await queue.next() == 1)
    }
}
