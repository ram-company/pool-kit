@_spi(PoolCLI) import PoolScheduling
@_spi(PoolCLI) import PoolSchedulingTesting
import Synchronization
import Testing

/// An activation handler runs each time the app becomes active, until its observation is cancelled.
struct ActivationObservationTests {
    final class Count: Sendable {
        let value = Mutex(0)
        func add() { value.withLock { $0 += 1 } }
        var now: Int { value.withLock { $0 } }
    }

    @Test func aCancelledObservationHearsNoMoreActivations() {
        let scheduler = ManualScheduler(info: [:])
        let kept = Count(), cancelled = Count()
        _ = scheduler.onActivation { kept.add() }
        let observation = scheduler.onActivation { cancelled.add() }

        scheduler.activate()
        observation.cancel()
        observation.cancel()
        scheduler.activate()

        #expect((kept.now, cancelled.now) == (2, 1))
    }

    @Test func cancellingRunsTheRemovalOnce() {
        let removals = Count()
        let observation = ActivationObservation { removals.add() }
        observation.cancel()
        observation.cancel()
        #expect(removals.now == 1)
    }
}
