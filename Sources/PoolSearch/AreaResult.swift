public import Foundation
import PoolSources

/// Areas with the input features they came from, kept as JSON so results can be written back as
/// the same GeoJSON with matches added.
@_spi(PoolCLI) public struct AreaCollection: Sendable {
    public var areas: [Area]
    /// One entry per feature: an area search gives one result for each, for the areas whose `feature` is its index.
    public var features: [Data]

    public init(areas: [Area], features: [Data]) {
        self.areas = areas
        self.features = features
    }
}

/// What an area search looks for inside each area, and how many matches it keeps.
@_spi(PoolCLI) public struct AreaSearchOptions: Sendable {
    public var texts: [String] = []
    public var perArea = 5
    public var distinct = true
    /// Two shots this similar are one moment.
    public var duplicateSimilarity = 0.9
    /// With text, matches scoring below this are left out, so an area without one has none.
    public var minimumScore: Double?
    /// Filters applied inside every area: dates, kinds, styles and the rest.
    public var filters = PhotoQuery()

    public init() { }
}

@_spi(PoolCLI) public struct AreaHit: Sendable, Hashable, Codable {
    public var id: String
    public var kind: String
    public var date: Date?
    public var score: Double?
    /// For a video, how far into the clip the best frame is.
    public var moment: Duration?
    public var meters: Double
    /// When the picks were verified, the probability the verifier gave that the photo shows the text.
    public var verified: Double?
    public var latitude: Double
    public var longitude: Double

    public init(
        id: String, kind: String, date: Date?, score: Double?, moment: Duration?, meters: Double, verified: Double?, latitude: Double, longitude: Double,
    ) {
        self.id = id
        self.kind = kind
        self.date = date
        self.score = score
        self.moment = moment
        self.meters = meters
        self.verified = verified
        self.latitude = latitude
        self.longitude = longitude
    }
}

@_spi(PoolCLI) public struct AreaResult: Sendable, Hashable, Codable {
    /// The input feature's position in the file.
    public var feature: Int
    public var name: String?
    /// Everything indexed inside the area, before picking.
    public var count: Int
    public var matches: [AreaHit]
    /// Photos inside left out as a near-duplicate of a pick, counted before verifying trims the picks.
    public var folded = 0

    enum CodingKeys: String, CodingKey { case feature, name, count = "photos", matches, folded }

    public init(feature: Int, name: String?, count: Int, matches: [AreaHit], folded: Int = 0) {
        self.feature = feature
        self.name = name
        self.count = count
        self.matches = matches
        self.folded = folded
    }
}
