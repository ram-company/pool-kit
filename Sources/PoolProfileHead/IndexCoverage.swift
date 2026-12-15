/// How much of a library's recent past the index holds: the person's own photos listed and those with a vector,
/// by the week they were taken in. A pass indexes newest first, so what is indexed is the most recent stretch.
@_spi(PoolCLI) public struct IndexCoverage: Sendable, Hashable {
    /// By weeks ago.
    private var listed = [Int: Int]()
    private var indexed = [Int: Int]()
    /// Whether the index has nothing left to embed: then every window is as read as it will get, and a photo
    /// still without a vector could not be embedded.
    public var isComplete = false
    /// How many whole weeks back the library's listing has reached; nil once the whole library is listed. While
    /// a first listing runs, older photos are not in the index at all, so they cannot count as listed.
    public var listedWeeks: Int?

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

    /// The share of the photos listed within `weeks` that have a vector: 1 when the window holds no photo, and
    /// under 1 for good when some of its photos could not be embedded. While the listing has not reached the window's far end, the part it has not
    /// reached counts as not indexed, by its share of the window's time.
    public func share(within weeks: Range<Int>) -> Double {
        func count(_ table: [Int: Int]) -> Int { table.reduce(0) { weeks.contains($1.key) ? $0 + $1.value : $0 } }
        let all = count(listed)
        let ofListed = all == 0 ? 1 : min(Double(count(indexed)) / Double(all), 1)
        guard let listedWeeks, listedWeeks < weeks.upperBound, !weeks.isEmpty else { return ofListed }
        return ofListed * Double(max(listedWeeks - weeks.lowerBound, 0)) / Double(weeks.count)
    }

    /// Whether `weeks` is read well enough to say that something does not show in it: nine tenths, so a few
    /// photos that never get a vector do not hold a value back for good. An index with nothing left to embed
    /// does not cover a window by that alone: photos that could not be embedded were not read.
    public func covers(_ weeks: Range<Int>) -> Bool {
        share(within: weeks) >= 0.9
    }

    /// Whether `weeks` is as read as it will get: every photo in it has a vector, or the index has nothing left
    /// to embed.
    public func isSettled(_ weeks: Range<Int>) -> Bool {
        isComplete || share(within: weeks) >= 1
    }

    /// Whether what is indexed is one recent stretch, as a pass that reads newest first leaves it. A pass told to
    /// start with some photos (an album, a search) indexes those first, and days picked by what they show say
    /// more of it than the person's days do.
    public var isOneStretch: Bool {
        guard !isComplete, let oldest = indexed.keys.max() else { return true }
        return covers(0..<oldest + 1)
    }
}
