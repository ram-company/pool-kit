/// What a person's own photos show, gathered in one pass over their stored vectors: for each day, which signals
/// its photos show and which country they were taken in. Days are the unit, so a burst or an afternoon counts once.
@_spi(PoolCLI) public struct ProfileEvidence: Sendable {
    /// The furthest back a trait reads.
    public static let window = 156

    let head: ProfileHead
    /// Days by how long ago they were: 0 is the day the profile was asked for.
    private(set) var days = [Int: Day]()
    private var margins: [Float]

    struct Day: Sendable {
        /// By signal index.
        var hits = [Int: Hit]()
        var countries = Set<String>()
    }

    struct Hit: Sendable {
        var photos: Int
        /// The best photo's score over the bar, and its id.
        var margin: Float
        var id: String

        mutating func count(id: String, margin: Float) {
            photos += 1
            if margin > self.margin { (self.margin, self.id) = (margin, id) }
        }
    }

    public init(head: ProfileHead) {
        self.head = head
        margins = [Float](repeating: 0, count: head.signals.count)
    }

    /// Photos with a vector counted so far, and the days they were taken on.
    public private(set) var photos = 0
    public var dayCount: Int { days.count }

    /// Whether a photo taken `daysAgo` is read at all: `add` ignores the others.
    public static func reads(daysAgo: Int) -> Bool {
        (0..<window * 7).contains(daysAgo)
    }

    /// Counts one of the person's own photos: its id, how many days ago it was taken, the country it was taken
    /// in when it has a place, and its stored vector. A vector of another model's size counts for the day only.
    public mutating func add(id: String, daysAgo: Int, country: String?, vector: UnsafeBufferPointer<Float16>) {
        guard Self.reads(daysAgo: daysAgo) else { return }
        photos += 1
        if let country { days[daysAgo, default: Day()].countries.insert(country) } else if days[daysAgo] == nil { days[daysAgo] = Day() }
        guard head.score(vector, into: &margins) else { return }
        for (signal, margin) in margins.enumerated() where margin >= 0 {
            days[daysAgo]!.hits[signal, default: Hit(photos: 0, margin: -.infinity, id: id)].count(id: id, margin: margin)
        }
    }

    /// The days with photos within `weeks`, as days ago, in no order.
    func activeDays(within weeks: Range<Int>) -> [Int] {
        days.keys.filter { weeks.contains($0 / 7) }
    }

    /// The days within `weeks` whose photos show `signal`, with the day's best photo.
    func showing(_ signal: Int, within weeks: Range<Int>) -> [(daysAgo: Int, hit: Hit)] {
        let needed = head.signals[signal].photos
        return days.compactMap { daysAgo, day in
            guard weeks.contains(daysAgo / 7), let hit = day.hits[signal], hit.photos >= needed else { return nil }
            return (daysAgo, hit)
        }
    }
}
