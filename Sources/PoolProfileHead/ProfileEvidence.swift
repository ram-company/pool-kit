/// What a person's own photos show, gathered in one pass over their stored vectors: for each day, which signals
/// its photos show and which country they were taken in. Days are the unit, so an afternoon counts once, and
/// within a day photos taken in one go count as one capture.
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

    /// Photos that show a signal within this many seconds of the one before are one capture: a burst, or the same
    /// scene taken a few times.
    static let burst = 120.0

    struct Hit: Sendable {
        /// When each photo over the bar was taken, in seconds, in no order.
        var taken = [Double]()
        /// Whether one of them is over the signal's strong bar.
        var isStrong = false
        /// The best photo's score over the bar, and its id.
        var margin: Float
        var id: String

        mutating func count(id: String, margin: Float, taken: Double, isStrong: Bool) {
            self.taken.append(taken)
            if isStrong { self.isStrong = true }
            if margin > self.margin { (self.margin, self.id) = (margin, id) }
        }

        /// The photos over the bar, those taken within `burst` of the one before counted once.
        var captures: Int {
            let times = taken.sorted()
            return times.indices.filter { $0 == 0 || times[$0] - times[$0 - 1] >= ProfileEvidence.burst }.count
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

    /// Counts one of the person's own photos: its id, how many days ago and when it was taken (`taken`, in
    /// seconds from any fixed moment), the country it was taken in when it has a place, and its stored vector. A
    /// vector of another model's size counts for the day only.
    public mutating func add(id: String, daysAgo: Int, taken: Double, country: String?, vector: UnsafeBufferPointer<Float16>) {
        guard Self.reads(daysAgo: daysAgo) else { return }
        photos += 1
        if let country { days[daysAgo, default: Day()].countries.insert(country) } else if days[daysAgo] == nil { days[daysAgo] = Day() }
        guard head.score(vector, into: &margins) else { return }
        for (signal, margin) in margins.enumerated() where margin >= 0 {
            let scorer = head.signals[signal]
            let isStrong = scorer.strong.map { margin >= $0 - scorer.bar } ?? false
            days[daysAgo]!.hits[signal, default: Hit(margin: -.infinity, id: id)].count(id: id, margin: margin, taken: taken, isStrong: isStrong)
        }
    }

    /// The days with photos within `weeks`, as days ago, in no order.
    func activeDays(within weeks: Range<Int>) -> [Int] {
        days.keys.filter { weeks.contains($0 / 7) }
    }

    /// The days within `weeks` whose photos show `signal`, with the day's best photo: a day with one photo over
    /// the signal's strong bar, or with as many captures over its bar as it asks for.
    func showing(_ signal: Int, within weeks: Range<Int>) -> [(daysAgo: Int, hit: Hit)] {
        let needed = head.signals[signal].photos
        return days.compactMap { daysAgo, day in
            guard weeks.contains(daysAgo / 7), let hit = day.hits[signal], hit.isStrong || hit.captures >= needed else { return nil }
            return (daysAgo, hit)
        }
    }
}
