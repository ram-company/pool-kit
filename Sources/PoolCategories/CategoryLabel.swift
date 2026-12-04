public import Foundation

/// A photo's auto album: the category a labeler picked for it, and whether it is sure enough to join the album.
@_spi(PoolCLI) public struct CategoryLabel: Sendable, Hashable {
    public var category: String
    public var inPool: Bool
    public var confidence: Float
    public var margin: Float
    /// The category a zero-shot vote picked, when the labeler took one.
    public var zeroShotCategory: String?

    public init(category: String, inPool: Bool, confidence: Float, margin: Float, zeroShotCategory: String?) {
        self.category = category
        self.inPool = inPool
        self.confidence = confidence
        self.margin = margin
        self.zeroShotCategory = zeroShotCategory
    }
}

@_spi(PoolCLI) extension CategoryLabel {
    /// The category a photo labeler gives a photo it is sure shows a screen: such a photo goes to the screenshot labeler.
    public static let screenshot = "Screenshot"
}

/// One auto album: its category, how many photos joined it and the newest one's date.
@_spi(PoolCLI) public struct CategorySummary: Sendable, Hashable, Encodable {
    public var category: String
    public var count: Int
    public var newest: Date?

    enum CodingKeys: String, CodingKey { case category, count = "photos", newest }

    public init(category: String, count: Int, newest: Date?) {
        self.category = category
        self.count = count
        self.newest = newest
    }
}

/// When a label joins its album: sure enough, clear of the runner-up, and not a category kept out of albums.
@_spi(PoolCLI) public struct CategoryGate: Sendable, Hashable {
    public var minimumConfidence: Float
    /// Top-1 minus top-2 probability.
    public var minimumMargin: Float
    /// Never albums: "Other" is the catch-all.
    public var excludedCategories: Set<String>

    public init(minimumConfidence: Float, minimumMargin: Float, excludedCategories: Set<String>) {
        self.minimumConfidence = minimumConfidence
        self.minimumMargin = minimumMargin
        self.excludedCategories = excludedCategories
    }

    public static let standard = CategoryGate(minimumConfidence: 0.5, minimumMargin: 0.15, excludedCategories: ["Other"])

    public func admits(_ category: String, confidence: Float, margin: Float) -> Bool {
        confidence >= minimumConfidence && margin >= minimumMargin && !excludedCategories.contains(category)
    }
}

/// Turns stored image vectors into labels, without pixels.
@_spi(PoolCLI) public protocol CategoryLabeling: Sendable {
    /// What its labels are stored under, beside other labelers': photos labelled under another revision are labelled again.
    /// Name the labeler in it (`photo3`), and change it whenever its labels change.
    var revision: String { get }
    /// One entry per vector, in order: nil for a vector it cannot label, such as another model's.
    func labels(for vectors: [[Float]]) async throws(CategoryError) -> [CategoryLabel?]
}

/// Why a labeler could not be made, installed or run.
public enum CategoryError: Error, Sendable, Hashable {
    /// Its files are missing or in a shape it does not read.
    case unreadable(String)
    /// Fetching, checking or placing its files failed, and why.
    case downloadFailed(String)
    case cancelled
}
