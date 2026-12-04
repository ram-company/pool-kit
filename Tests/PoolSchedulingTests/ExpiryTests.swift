@_spi(PoolCLI) import PoolScheduling
import Synchronization
import Testing

/// One grant's expiry runs every handler once, those added late included.
struct ExpiryTests {
    @Test func aHandlerAddedRightAfterTheTimeRanOutAndWasEndedRuns() {
        let expiry = Expiry()
        // UIKit's wrap-up time: its handler runs the ones added, then ends the time itself.
        expiry.expire()
        #expect(expiry.complete())
        let ran = Mutex(false)
        expiry.add { ran.withLock { $0 = true } }
        #expect(ran.withLock { $0 })
    }

    @Test func aHandlerAddedAfterTheTimeWasGivenBackUnexpiredNeverRuns() {
        let expiry = Expiry()
        #expect(expiry.complete())
        let ran = Mutex(false)
        expiry.add { ran.withLock { $0 = true } }
        expiry.expire()
        #expect(!ran.withLock { $0 })
    }
}
