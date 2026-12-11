internal import Accelerate

/// Holds an app's items against a library in one pass over its stored vectors: for each item, how alike the best
/// photo of each day is, and from those the mean over its best days. A day counts once, so a burst does not, and an
/// interest shows as many days that hold something like the item.
@_spi(PoolCLI) public struct FitTally: Sendable {
    /// The furthest back it reads, in weeks: two years.
    public static let window = 104
    /// The days an item's score is the mean of.
    static let bestDays = 20

    private let dimension: Int
    private let count: Int
    /// One row per item.
    private let items: [Float]
    /// By days ago: the best cosine of the day per item.
    private var best = [Int: [Float]]()
    private var scratch: [Float]

    /// `items` are unit vectors of one size, from the model whose vectors the library holds.
    public init(items: [[Float]]) {
        let dimension = items.first?.count ?? 0
        self.dimension = dimension
        count = items.count
        self.items = items.flatMap { $0.count == dimension ? $0 : [Float](repeating: 0, count: dimension) }
        scratch = [Float](repeating: 0, count: count)
    }

    /// Days with photos read so far.
    public var days: Int { best.count }

    /// Counts one photo taken `daysAgo`, and says whether it did: a photo outside the window or with a vector of
    /// another size is ignored.
    @discardableResult public mutating func add(daysAgo: Int, vector: UnsafeBufferPointer<Float16>) -> Bool {
        guard (0..<Self.window * 7).contains(daysAgo), count > 0, vector.count == dimension, let halves = vector.baseAddress else { return false }
        withUnsafeTemporaryAllocation(of: Float.self, capacity: dimension) { floats in
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: halves), height: 1, width: vImagePixelCount(dimension), rowBytes: dimension * 2)
            var destination = vImage_Buffer(data: floats.baseAddress, height: 1, width: vImagePixelCount(dimension), rowBytes: dimension * 4)
            vImageConvert_Planar16FtoPlanarF(&source, &destination, vImage_Flags(kvImageNoFlags))
            vDSP_mmul(items, 1, floats.baseAddress!, 1, &scratch, 1, vDSP_Length(count), 1, vDSP_Length(dimension))
        }
        // Taken out of the table while it changes, so the day's row is not copied for every photo.
        if var day = best.removeValue(forKey: daysAgo) {
            vDSP_vmax(day, 1, scratch, 1, &day, 1, vDSP_Length(count))
            best[daysAgo] = day
        } else {
            best[daysAgo] = scratch
        }
        return true
    }

    /// Each item's score, in the items' order: the mean, over its best days, of the day's best cosine. Zero for
    /// every item while no day is read.
    public func scores() -> [Double] {
        (0..<count).map { item in
            let top = best.values.map { $0[item] }.sorted(by: >).prefix(Self.bestDays)
            return top.isEmpty ? 0 : Double(top.reduce(0, +)) / Double(top.count)
        }
    }
}

/// The scores at which an item fits or does not, measured for one search model on public photos: at `unlikely`
/// and under, the library shows nothing like the item; at `likely` and over, it does.
@_spi(PoolCLI) public struct FitBars: Sendable, Hashable {
    /// At this score and under, the library shows nothing like the item.
    public var unlikely: Double
    /// At this score and over, the library shows the item or things like it on many days.
    public var likely: Double

    /// Bars measured for one model and one kind of item.
    public init(unlikely: Double, likely: Double) {
        self.unlikely = unlikely
        self.likely = likely
    }

    /// SigLIP 2's bars for an item given as text and as a picture. On simulated libraries of public photos, 99 in
    /// 100 items at or under `unlikely` were no interest of the library's, and 9 in 10 at or over `likely` were one.
    public static let siglip2Text = FitBars(unlikely: 0.071, likely: 0.099)
    public static let siglip2Image = FitBars(unlikely: 0.714, likely: 0.807)

    /// A score as a fit from 0 to 1: `unlikely` is 0.25 and `likely` is 0.75, straight between and beyond.
    public func fit(_ score: Double) -> Double {
        min(max(0.25 + 0.5 * (score - unlikely) / (likely - unlikely), 0), 1)
    }
}
