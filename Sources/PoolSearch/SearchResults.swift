public import Foundation
public import PoolSources

public struct AreaMatch: Sendable, Hashable, Codable {
    /// Position of the area in the query's area list.
    public var index: Int
    public var name: String?
    public var meters: Double

    public init(index: Int, name: String?, meters: Double) {
        self.index = index
        self.name = name
        self.meters = meters
    }
}

public struct Match: Sendable, Hashable, Codable {
    public var photo: PhotoRecord
    /// Cosine similarity to the search text or photo; nil for searches without a semantic part. With several
    /// texts it is their average direction's, or the closest text's with `PhotoQuery.TextMatch.any`.
    public var score: Double?
    /// The photo's cosine similarity to each of `PhotoQuery.texts`, in their order, on the same scale as `score`;
    /// for a video, each text's closest frame. Empty for a search without texts.
    public var textScores: [Double] = []
    public var area: AreaMatch?
    /// For a video, how far into the clip the frame that matched best is.
    public var moment: Duration?
    /// With hybrid ranking, the fused rank score that ordered this photo among the photos with words;
    /// nil for a photo without words, which keeps its place by `score`.
    public var fusion: Double?
    /// Why the photo is among the results, from what the index holds: words first, then the place, the
    /// dates and the auto album. Empty for a photo found by what it shows alone.
    public var reasons: [Reason] = []

    public init(photo: PhotoRecord, score: Double?, area: AreaMatch?, moment: Duration? = nil) {
        self.photo = photo
        self.score = score
        self.area = area
        self.moment = moment
    }

    private enum CodingKeys: String, CodingKey {
        case photo, score, textScores, area, moment, fusion, reasons
    }

    /// A match saved before `textScores` or `reasons` existed still reads, with them empty.
    public init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        photo = try saved.decode(PhotoRecord.self, forKey: .photo)
        score = try saved.decodeIfPresent(Double.self, forKey: .score)
        textScores = try saved.decodeIfPresent([Double].self, forKey: .textScores) ?? []
        area = try saved.decodeIfPresent(AreaMatch.self, forKey: .area)
        moment = try saved.decodeIfPresent(Duration.self, forKey: .moment)
        fusion = try saved.decodeIfPresent(Double.self, forKey: .fusion)
        reasons = try saved.decodeIfPresent([Reason].self, forKey: .reasons) ?? []
    }

    /// One fact the index holds that put a photo among a search's results. An app words it: no model
    /// writes these, and none is a guess.
    public enum Reason: Sendable, Hashable, Codable {
        /// Words the search asked for that the text read from the photo holds, in the order asked: the
        /// words of `PhotoQuery.words`, then the search text's words that tell photos apart, whether or not
        /// words ranked the search.
        case words([String])
        /// The place that let the photo through a place filter: its own place as the index names it, or, for a
        /// photo inside the outline of a place nothing is filed under (a district), the name asked for.
        case place(String)
        /// The dates the search asked for, which the photo's date lies in: `from` is included, `to` is not.
        case dates(from: Date?, to: Date?)
        /// The photo's auto album, when the search asked for auto albums.
        case category(String)
    }
}

/// Where and when one photo was taken: what a map or a timeline of the whole library needs of it, and no more.
public struct PhotoLocation: Sendable, Hashable, Codable {
    /// The photo's id, as `PhotoRecord.id`.
    public var id: String
    /// The `AssetSource.id` it came from, as `PhotoRecord.source`.
    public var source: String
    public var coordinate: Coordinate
    /// When it was taken; nil when its source gives no date.
    public var date: Date?

    public init(id: String, source: String, coordinate: Coordinate, date: Date?) {
        self.id = id
        self.source = source
        self.coordinate = coordinate
        self.date = date
    }
}

public struct SearchResults: Sendable, Hashable, Codable {
    public var matches: [Match]
    /// Photos that pass the filters, before `PhotoQuery.distinct` folds any.
    public var totalCount: Int
    /// Whether a later page holds anything. With `PhotoQuery.distinct` the count cannot say: every photo
    /// left may fold into a result already shown.
    public var hasMore: Bool
    public var coverage: IndexProgress
    public var partial: Bool
    /// Filters this search used whose opt-in job has not covered the whole library: results can only
    /// come from the photos it has.
    public var filterCoverage: [FilterCoverage] = []
    /// Place names that were taken to mean something other than the name as typed.
    public var resolved: [ResolvedPlace] = []
    /// What every name a filter was given was taken for, whether or not any photo matched.
    public var resolvedFilters: [ResolvedFilter] = []

    public init(matches: [Match], totalCount: Int, hasMore: Bool, coverage: IndexProgress, partial: Bool) {
        self.matches = matches
        self.totalCount = totalCount
        self.hasMore = hasMore
        self.coverage = coverage
        self.partial = partial
    }
}

public struct FilterCoverage: Sendable, Hashable, Codable {
    /// The filters that only see photos an opt-in job has read.
    @frozen public enum Filter: String, Sendable, Hashable, Codable, CaseIterable {
        /// Words in the text read from a photo; the text job reads them.
        case words
        /// The app that made a photo; the creators job reads it.
        case creator
        /// Ranking by the photos' words too; the text job reads them.
        case hybrid
        /// Nobody but the people named; the face job reads who is in a photo.
        case alone
    }

    public var filter: Filter
    /// Photos the job has covered, of those it applies to.
    public var covered: Int
    public var of: Int

    public init(filter: Filter, covered: Int, of: Int) {
        self.filter = filter
        self.covered = covered
        self.of = of
    }
}
