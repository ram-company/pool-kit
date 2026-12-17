@testable import SearchEmbeddingKit
import Testing

/// Model loads take turns; a Core ML load cannot be cancelled, so one that never returns must not keep its turn for good.
@Suite struct ModelPreparationGateTests {
    @Test(.timeLimit(.minutes(1))) func aPreparationThatNeverReturnsGivesUpItsTurnAfterTheLimit() async throws {
        let gate = CoreMLModelPreparationGate(permitLimit: .seconds(2))
        let (never, stuck) = AsyncStream.makeStream(of: Void.self)
        let (entered, enter) = AsyncStream.makeStream(of: Void.self)
        let first = Task {
            try await gate.withPermit {
                enter.yield()
                for await _ in never { }
            }
        }
        for await _ in entered { break }
        let next = Task { try await gate.withPermit { true } }
        let waited = Task {
            try await Task.sleep(for: .seconds(20))
            next.cancel()
        }
        #expect(try await next.value)
        waited.cancel()
        // The first returns late, with its turn long given up: it must not end the turn of whoever holds one now.
        let running = Running()
        let (held, hold) = AsyncStream.makeStream(of: Void.self)
        let (holding, holds) = AsyncStream.makeStream(of: Void.self)
        let third = Task {
            try await gate.withPermit {
                await running.enter()
                holds.yield()
                for await _ in held { }
                await running.leave()
            }
        }
        for await _ in holding { break }
        stuck.finish()
        try await first.value
        let fourth = Task {
            try await gate.withPermit {
                await running.enter()
                await running.leave()
            }
        }
        // Well inside the third's own limit.
        try await Task.sleep(for: .milliseconds(100))
        hold.finish()
        try await third.value
        try await fourth.value
        #expect(await running.most == 1)
    }

    @Test func preparationsWithinTheLimitRunOneAtATime() async throws {
        let gate = CoreMLModelPreparationGate()
        let running = Running()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await gate.withPermit {
                        await running.enter()
                        try await Task.sleep(for: .milliseconds(5))
                        await running.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await running.most == 1)
    }
}

private actor Running {
    private var now = 0
    private(set) var most = 0

    func enter() {
        now += 1
        most = max(most, now)
    }

    func leave() { now -= 1 }
}
