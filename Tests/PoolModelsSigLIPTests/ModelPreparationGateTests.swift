@testable import SearchEngineKit
import Testing

/// Model loads take turns; a Core ML load cannot be cancelled, so one that never returns must not keep its turn for good.
@Suite struct ModelPreparationGateTests {
    @Test(.timeLimit(.minutes(1))) func aPreparationThatNeverReturnsGivesUpItsTurnAfterTheLimit() async throws {
        let gate = CoreMLModelPreparationGate(permitLimit: .milliseconds(100))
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
            try await Task.sleep(for: .seconds(5))
            next.cancel()
        }
        #expect(try await next.value)
        waited.cancel()
        // The first returns late: its turn is not given up twice, so a third still waits for whoever holds it.
        let (held, hold) = AsyncStream.makeStream(of: Void.self)
        let third = Task { try await gate.withPermit { for await _ in held { } } }
        stuck.finish()
        try await first.value
        let order = Task { try await gate.withPermit { true } }
        try await Task.sleep(for: .milliseconds(30))
        hold.finish()
        try await third.value
        #expect(try await order.value)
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
