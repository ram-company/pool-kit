/// Which nearest neighbours Similar shows for one photo. A source whose best match clears `absoluteFloor` keeps the
/// floors tuned on screenshots: at least `absoluteFloor` and at least `relativeToBest` of the best score. A source
/// whose best match does not (a camera photo with no near-duplicate) still shows its nearest ones instead of
/// nothing: those within `fallbackMargin` of the best and above `fallbackFloor`, at most `fallbackLimit`. A source
/// that clears the floor never shows fewer than that fallback would. A source whose best match is under
/// `fallbackFloor` but at least `lowFloor` shows only its few nearest, `lowLimit` at most, within `fallbackMargin` of
/// the best and never under `lowFloor`; below `lowFloor` it shows nothing.
public struct SimilarScorePolicy: Equatable, Sendable {

    // MARK: Static Properties

    /// Single-photo Similar.
    public static let standard = SimilarScorePolicy(
        absoluteFloor: 0.80,
        relativeToBest: 0.83,
        fallbackFloor: 0.70,
        fallbackMargin: 0.04,
        fallbackLimit: 12,
        lowFloor: 0.55,
        lowLimit: 6,
    )

    // MARK: Properties

    public let absoluteFloor: Float
    public let relativeToBest: Float
    /// Nil turns the nearest fallback off: a source below `absoluteFloor` shows nothing.
    public let fallbackFloor: Float?
    public let fallbackMargin: Float
    public let fallbackLimit: Int
    /// Nil: a source under `fallbackFloor` shows nothing.
    public let lowFloor: Float?
    public let lowLimit: Int

    // MARK: Lifecycle

    public init(absoluteFloor: Float,
                relativeToBest: Float,
                fallbackFloor: Float? = nil,
                fallbackMargin: Float = 0,
                fallbackLimit: Int = 0,
                lowFloor: Float? = nil,
                lowLimit: Int = 0) {
        self.absoluteFloor = absoluteFloor
        self.relativeToBest = relativeToBest
        self.fallbackFloor = fallbackFloor
        self.fallbackMargin = fallbackMargin
        self.fallbackLimit = fallbackLimit
        self.lowFloor = lowFloor
        self.lowLimit = lowLimit
    }

    // MARK: Functions

    /// The candidates to show, best first, from candidates sorted best first.
    public func select<Candidate>(_ candidates: [Candidate],
                                  score: (Candidate) -> Float,
                                  limit: Int) -> [Candidate] {
        guard let best = candidates.first.map(score) else {
            return []
        }
        if let fallbackFloor, best < fallbackFloor {
            guard let lowFloor, best >= lowFloor else {
                return []
            }
            return Array(candidates.filter { score($0) >= max(lowFloor, best - fallbackMargin) }
                .prefix(min(limit, lowLimit)))
        }
        let nearest: [Candidate] =
            if let fallbackFloor {
                Array(candidates.filter { score($0) >= max(fallbackFloor, best - fallbackMargin) }
                    .prefix(min(limit, fallbackLimit)))
            } else {
                []
            }
        guard best >= absoluteFloor else {
            return nearest
        }
        let threshold = max(absoluteFloor, best * relativeToBest)
        let floored = Array(candidates.filter { score($0) >= threshold }.prefix(limit))
        // Monotonic in the best score: a source that clears the floor never shows fewer than the nearest fallback
        // would have shown it. Both lists are best-first prefixes, so the longer holds the shorter.
        return floored.count >= nearest.count ? floored : nearest
    }
}
