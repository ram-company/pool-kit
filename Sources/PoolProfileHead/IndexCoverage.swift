/// How much of a library's recent past the index holds: the person's own photos listed and those with a vector,
/// by the week they were taken in. A pass indexes newest first, so what is indexed is the most recent stretch.
@_spi(PoolCLI) public struct IndexCoverage: Sendable, Hashable {
    /// By weeks ago.
    private var listed = [Int: Int]()
    private var indexed = [Int: Int]()
    /// Whether the index has nothing left to embed: then every window is covered, whatever failed to embed.
    public var isComplete = false

    /// Nothing listed yet.
    public init() { }

    /// Counts one listed photo taken `daysAgo`.
    public mutating func list(daysAgo: Int) {
        listed[daysAgo / 7, default: 0] += 1
    }

    /// Counts one photo with a vector taken `daysAgo`.
    public mutating func index(daysAgo: Int) {
        indexed[daysAgo / 7, default: 0] += 1
    }

    /// The share of the photos listed within `weeks` that have a vector: 1 once the index is complete or when
    /// the window holds no photo.
    public func share(within weeks: Range<Int>) -> Double {
        if isComplete { return 1 }
        func count(_ table: [Int: Int]) -> Int { table.reduce(0) { weeks.contains($1.key) ? $0 + $1.value : $0 } }
        let all = count(listed)
        return all == 0 ? 1 : min(Double(count(indexed)) / Double(all), 1)
    }

    /// Whether `weeks` is read well enough to say that something does not show in it: nine tenths, so a few
    /// photos that never get a vector do not hold a value back for good.
    public func covers(_ weeks: Range<Int>) -> Bool {
        share(within: weeks) >= 0.9
    }
}
