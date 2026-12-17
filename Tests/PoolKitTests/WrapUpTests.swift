import Darwin
import Foundation
import Synchronization
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolSchedulingTesting
import Testing

/// Every writer the host starts asks for time to finish when the app leaves, and lets go of the index the moment it runs out.
@Suite(.serialized) struct WrapUpTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "pool-wrap-up-\(UUID().uuidString)")

    @available(macOS 26, iOS 26, visionOS 26, *)
    func index(scheduler: ManualScheduler, batches: SlowBackend.Batches) throws -> PhotoIndex {
        var config = try writerConfig(directory: directory, count: 16, backend: SlowBackend(delay: .zero, batches: batches))
        config.scheduler = scheduler
        return PhotoIndex(config: config)
    }

    /// UIKit calls the expiry synchronously on the main thread and suspends the app once it returns, so the lock is free by then.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassTheHostStartedLetsGoOfTheLockTheMomentItsTimeRunsOut() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(info: [:])
        let batches = SlowBackend.Batches(held: true)
        let index = try index(scheduler: scheduler, batches: batches)
        let pass = Task { try await index.index() }
        await batches.firstStarted()
        #expect(IndexLock.holder(for: index.writer.database) != nil)

        let time = try #require(scheduler.wrapUps.first { $0.identifier == IndexWriter.wrapUpName })
        time.expire()
        #expect(IndexLock.holder(for: index.writer.database) == nil)

        await #expect(throws: PhotoIndexError.self) { try await pass.value }
        #expect(time.completions.count == 1)
        #expect(!index.writer.isWriting)
    }

    /// A write that takes a moment to unwind, as an interrupted SQLite statement rolls back, keeps the lock until it
    /// has: another process that took the lock at once would find the database still busy. On the main actor, as UIKit calls it.
    @MainActor @Test @available(macOS 26, iOS 26, visionOS 26, *) func anExpiryLetsGoOfTheLockOnlyOnceTheWriteHasUnwound() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(info: [:])
        let index = try index(scheduler: scheduler, batches: SlowBackend.Batches())
        let started = AsyncStream.makeStream(of: Void.self)
        let unwound = Mutex(false)
        let write = Task {
            try await index.writer.pass(for: nil, open: index.opener(.writing), progress: { _ in }) { _, _ in
                started.continuation.yield()
                // Deaf to the stop for a moment, as a statement is while it rolls back.
                usleep(300_000)
                unwound.withLock { $0 = true }
                return .success(())
            }
        }
        for await _ in started.stream { break }
        let time = try #require(scheduler.wrapUps.first { $0.identifier == IndexWriter.wrapUpName })
        time.expire()
        #expect(unwound.withLock { $0 })
        #expect(IndexLock.holder(for: index.writer.database) == nil)
        _ = try? await write.value
    }

    /// Time that has run out before the writer holds anything: it takes nothing, so nothing is left held.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func timeThatRunsOutBeforeTheWriterStartsLeavesNothingHeld() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(info: [:])
        scheduler.expireWrapUpTimeWhenGiven(true)
        let index = try index(scheduler: scheduler, batches: SlowBackend.Batches())
        await #expect(throws: PhotoIndexError.self) { try await index.index() }
        #expect(IndexLock.holder(for: index.writer.database) == nil)
        #expect(!index.writer.isWriting)
    }

    /// A job that ends after another process began one of its kind leaves that one's record: each ends only its own.
    @Test func aJobEndsOnlyItsOwnRecord() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let mine = UnfinishedWork(kind: .text, started: Date(timeIntervalSince1970: 1))
        let theirs = UnfinishedWork(kind: .text, started: Date(timeIntervalSince1970: 2))
        WorkIntents(directory: directory).begin(mine)
        WorkIntents(directory: directory).begin(theirs)
        WorkIntents(directory: directory).end(mine)
        #expect(WorkIntents(directory: directory).all == [theirs])
        WorkIntents(directory: directory).end(theirs)
        #expect(WorkIntents(directory: directory).all.isEmpty)
    }

    /// An entry an older version kept in the one shared file is retired, never rewritten, when its kind begins again:
    /// once that job ends, nothing of the kind is left, and the shared file is never written by this version.
    @Test func olderWorkIsRetiredWhenItsKindBeginsAgain() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let intents = WorkIntents(directory: directory)
        let olderText = UnfinishedWork(kind: .text, started: Date(timeIntervalSince1970: 1))
        let olderPass = UnfinishedWork(kind: .index, started: Date(timeIntervalSince1970: 2))
        let shared = try JSONSerialization.data(withJSONObject: ["work": [olderText, olderPass].map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }])
        try shared.write(to: intents.file)
        #expect(intents.all == [olderText, olderPass])

        let again = UnfinishedWork(kind: .text, started: Date(timeIntervalSince1970: 3))
        intents.begin(again)
        #expect(intents.all == [olderPass, again])
        intents.end(again)
        #expect(intents.all == [olderPass])
        #expect(try Data(contentsOf: intents.file) == shared)
        intents.end(olderPass)
        #expect(intents.all.isEmpty)
    }

    /// A cut between writing a job's record and removing the older one leaves both: the newer stands for the kind.
    @Test func ofTwoRecordsOfAKindTheNewerStands() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let intents = WorkIntents(directory: directory)
        let older = UnfinishedWork(kind: .text, started: Date(timeIntervalSince1970: 1))
        let newer = UnfinishedWork(kind: .text, started: Date(timeIntervalSince1970: 2))
        try JSONEncoder().encode(older).write(to: intents.file(for: older))
        try JSONEncoder().encode(newer).write(to: intents.file(for: newer))
        #expect(intents.all == [newer])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassThatEndsGivesItsTimeBack() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(info: [:])
        let index = try index(scheduler: scheduler, batches: SlowBackend.Batches())
        _ = try await index.index()
        let time = try #require(scheduler.wrapUps.first { $0.identifier == IndexWriter.wrapUpName })
        #expect(time.completions == [true])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withoutBackgroundTimeAPassStillRuns() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler(info: [:])
        scheduler.giveWrapUpTime(false)
        let index = try index(scheduler: scheduler, batches: SlowBackend.Batches())
        #expect(try await index.index().embedded == 16)
    }
}
