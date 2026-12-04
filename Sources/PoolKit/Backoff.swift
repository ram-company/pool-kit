import Foundation
import PoolSources

/// How long to wait before each try again: `base` × `growth`^attempt, moved up or down by a random share of at
/// most `jitter`, and kept within `base`…`max`.
package struct Backoff: Sendable, Hashable {
    package var base: Duration
    package var growth: Double
    package var jitter: Double
    package var max: Duration

    package init(base: Duration, growth: Double, jitter: Double, max: Duration) {
        self.base = base
        self.growth = growth
        self.jitter = jitter
        self.max = max
    }

    /// About 1, 2.7, 7.4, 20 and 55 seconds, then a minute.
    package static let standard = Backoff(base: .seconds(1), growth: M_E, jitter: 0.113, max: .seconds(60))

    /// The wait before try `attempt`, counted from 0; a result too large to hold is `max`.
    package func delay(attempt: Int, using generator: inout some RandomNumberGenerator) -> Duration {
        let low = base.seconds, high = Swift.max(low, max.seconds)
        // One draw of 53 bits mapped onto -jitter..<jitter: no rejection loop, so any generator returns.
        let unit = Double(generator.next() >> 11) * 0x1p-53
        let share = jitter > 0 ? (2 * unit - 1) * jitter : 0
        let seconds = low * pow(growth, Double(Swift.max(0, attempt))) * (1 + share)
        guard seconds.isFinite else { return .seconds(high) }
        return .seconds(Swift.min(high, Swift.max(low, seconds)))
    }
}
