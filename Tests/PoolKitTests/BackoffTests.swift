import Foundation
@testable import PoolKit
import PoolSources
import Testing

/// Always the same number, so the jitter's share is fixed.
private struct FixedGenerator: RandomNumberGenerator {
    let value: UInt64
    mutating func next() -> UInt64 { value }
}

struct BackoffTests {
    private func seconds(_ backoff: Backoff, attempt: Int, value: UInt64 = 0) -> Double {
        var generator = FixedGenerator(value: value)
        return backoff.delay(attempt: attempt, using: &generator).seconds
    }

    @Test func withoutJitterEachWaitIsTheBaseGrownOnceMorePerAttemptUpToTheMax() {
        var backoff = Backoff.standard
        backoff.jitter = 0
        let waits = (0 ... 6).map { seconds(backoff, attempt: $0) }
        let expected = [1, M_E, pow(M_E, 2), pow(M_E, 3), pow(M_E, 4), 60, 60]
        for (wait, want) in zip(waits, expected) { #expect(abs(wait - want) < 1e-9) }
    }

    @Test func theJitterMovesAWaitByAtMostItsShareEitherWay() {
        let backoff = Backoff.standard
        let unjittered = pow(M_E, 2)
        let lowest = seconds(backoff, attempt: 2, value: 0)
        let highest = seconds(backoff, attempt: 2, value: .max)
        #expect(abs(lowest - unjittered * (1 - 0.113)) < 1e-6)
        #expect(highest <= unjittered * (1 + 0.113) + 1e-6)
        #expect(highest > unjittered * (1 + 0.112))
    }

    @Test func aWaitNeverFallsBelowTheBaseNorRisesAboveTheMax() {
        let backoff = Backoff.standard
        // The first wait moved down stays at the base; one moved up past the max stays at the max.
        #expect(seconds(backoff, attempt: 0, value: 0) == 1)
        #expect(seconds(backoff, attempt: 4, value: .max) == 60)
        #expect(seconds(backoff, attempt: -3) == 1)
    }

    @Test func aWaitTooLargeToHoldIsTheMax() {
        var backoff = Backoff.standard
        #expect(seconds(backoff, attempt: .max) == 60)
        backoff.growth = .infinity
        #expect(seconds(backoff, attempt: 1) == 60)
        backoff.growth = .nan
        #expect(seconds(backoff, attempt: 1) == 60)
    }
}
