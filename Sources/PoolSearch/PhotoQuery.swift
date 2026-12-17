public import Foundation
public import PoolSources

/// What to search for, as plain data: the CLI builds it from flags and MCP from JSON.
public struct PhotoQuery: Sendable, Hashable, Codable {
    public typealias Kind = PhotoKind

    public enum Sort: String, Sendable, Hashable, Codable {
        case relevance, newest, oldest
    }

    @frozen public enum Orientation: String, Sendable, Hashable, Codable, CaseIterable {
        case landscape, portrait, square
    }

    /// How several `texts` rank a photo.
    @frozen public enum TextMatch: String, Sendable, Hashable, Codable, CaseIterable {
        /// One target, the texts' average direction: steadier when they are wordings of one thing.
        case average
        /// Each text on its own, and a photo scores its closest: for texts that name different things.
        case any
    }

    /// How several `people` admit a photo.
    @frozen public enum PeopleMatch: String, Sendable, Hashable, Codable, CaseIterable {
        /// Every one of them is in the photo.
        case all
        /// At least one of them is.
        case any
    }

    /// What the photo shows. Several wordings are averaged, which is steadier than any one, unless
    /// `textMatch` is `.any`.
    public var texts: [String] = []
    /// With several `texts`: `.average` ranks by their average direction, `.any` by the closest text, so
    /// `minimumScore` asks that one of them comes that close. `Match.textScores` has each text's score either way.
    public var textMatch = TextMatch.average
    /// Leave out photos closer to any of these than to `texts`.
    public var excludedTexts: [String] = []
    /// Fold near-duplicates (bursts, retakes) so the results differ.
    public var distinct = false
    /// Another library photo whose look to match.
    public var similarTo: String?
    public var from: Date?
    public var to: Date?
    public var areas: [Area] = []
    public var boxes: [BoundingBox] = []
    public var kinds: Set<Kind> = []
    /// Only photos from these sources (`photos`, `folder:/path`); empty means every source.
    public var sources: Set<String> = []
    public var excludeScreenshots = false
    public var favoritesOnly = false
    /// Any of these capture styles (Portrait, panorama, burst, slo-mo…).
    public var traits: PhotoTraits = []
    /// Only photos edited in Photos.
    public var editedOnly = false
    /// Text visible in the photo holds all of these words. Only photos whose text was read can match:
    /// `PhotoIndex.readText(in:)` reads it, or `Indexer.readText` for a host with its own composition.
    public var words: Set<String> = []
    /// Taken in any of these places: a town, city, region or country, in any language or script.
    public var places: Set<String> = []
    /// Every one of these people is in the photo, or one of them with `peopleMatch` `.any`: a person's name, an id,
    /// `me`, or the id of a group nobody named (`g12`), which holds until faces are grouped again and then has gone or
    /// names the group as it is now. A group's id goes before a person whose name is the same in another case.
    public var people: Set<String> = []
    /// With several `people`: `.all` asks for every one of them in a photo, `.any` for one of them at least.
    public var peopleMatch = PeopleMatch.all
    /// With `people`: nobody else is in the photo, by the faces the index read. A person turned away or
    /// too small to read is not a face, so the photo still counts as theirs alone; a photo no face
    /// pass has read is left out, since nothing says who is in it.
    public var alone = false
    /// In any of these events, by `PhotoRecord.event`.
    public var events: Set<Int64> = []
    /// In any of these albums, by title (any case) or id.
    public var albums: Set<String> = []
    /// Made by any of these apps (lowercased bundle ids), among photos whose creator was read.
    public var creators: Set<String> = []

    /// Place names that have outlines, each with its outlines (`PlaceOutlines.apply` puts them here rather than
    /// in `places`), until `SearchIndex.settled` decides per name whether an outline or the name is the place the
    /// index means. A saved query keeps them, since only the host can work them out again.
    public var placeCandidates: [String: [[Area]]] = [:]
    /// What the index worked out when it settled this query. An app reads it; only PoolKit sets it, and it is not saved.
    public package(set) var resolution = QueryResolution()

    /// Rank by image vectors and by the photos' words together: text read from them and descriptions.
    /// `PhotoIndex.search(text:limit:)` does so by itself once text was read; a query that leaves this false ranks by meaning alone.
    public var hybrid = false

    /// Auto albums: the category a classifier gives a photo (food, music, twitter_post…).
    public var categories: Set<String> = []
    public var minimumRating: Int?
    /// Text in the caption or keywords set in Photos.
    public var caption: String?
    public var hasLocation: Bool?
    /// Only videos at least this long.
    public var minimumDuration: Duration?
    /// Only videos at most this long.
    public var maximumDuration: Duration?
    public var orientation: Orientation?
    public var minimumScore: Double?
    public var sort: Sort = .relevance
    public var limit = 50
    public var offset = 0
    /// Search what is indexed so far instead of failing while indexing.
    public var allowPartial = false

    public init() { }

    /// The saved form: only what a caller asks for.
    private enum CodingKeys: String, CodingKey {
        case texts, textMatch, excludedTexts, distinct, similarTo, from, to, areas, boxes, kinds, sources, excludeScreenshots, favoritesOnly
        case traits, editedOnly, words, places, placeCandidates, people, peopleMatch, alone, events, albums, creators, hybrid, categories
        case minimumRating, caption, hasLocation, minimumDuration, maximumDuration, orientation, minimumScore, sort, limit, offset, allowPartial
    }

    /// A key a saved query lacks keeps its default, so a query saved by an earlier version still reads.
    public init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) throws -> T { try saved.decodeIfPresent(T.self, forKey: key) ?? fallback }
        texts = try read(.texts, texts)
        textMatch = try read(.textMatch, textMatch)
        excludedTexts = try read(.excludedTexts, excludedTexts)
        distinct = try read(.distinct, distinct)
        similarTo = try saved.decodeIfPresent(String.self, forKey: .similarTo)
        from = try saved.decodeIfPresent(Date.self, forKey: .from)
        to = try saved.decodeIfPresent(Date.self, forKey: .to)
        areas = try read(.areas, areas)
        boxes = try read(.boxes, boxes)
        kinds = try read(.kinds, kinds)
        sources = try read(.sources, sources)
        excludeScreenshots = try read(.excludeScreenshots, excludeScreenshots)
        favoritesOnly = try read(.favoritesOnly, favoritesOnly)
        traits = try read(.traits, traits)
        editedOnly = try read(.editedOnly, editedOnly)
        words = try read(.words, words)
        places = try read(.places, places)
        placeCandidates = try read(.placeCandidates, placeCandidates)
        people = try read(.people, people)
        peopleMatch = try read(.peopleMatch, peopleMatch)
        alone = try read(.alone, alone)
        events = try read(.events, events)
        albums = try read(.albums, albums)
        creators = try read(.creators, creators)
        hybrid = try read(.hybrid, hybrid)
        categories = try read(.categories, categories)
        minimumRating = try saved.decodeIfPresent(Int.self, forKey: .minimumRating)
        caption = try saved.decodeIfPresent(String.self, forKey: .caption)
        hasLocation = try saved.decodeIfPresent(Bool.self, forKey: .hasLocation)
        minimumDuration = try saved.decodeIfPresent(Duration.self, forKey: .minimumDuration)
        maximumDuration = try saved.decodeIfPresent(Duration.self, forKey: .maximumDuration)
        orientation = try saved.decodeIfPresent(Orientation.self, forKey: .orientation)
        minimumScore = try saved.decodeIfPresent(Double.self, forKey: .minimumScore)
        sort = try read(.sort, sort)
        limit = try read(.limit, limit)
        offset = try read(.offset, offset)
        allowPartial = try read(.allowPartial, allowPartial)
    }

    public var hasSemanticPart: Bool { !texts.isEmpty || similarTo != nil }

    /// The exact region test (circles and polygons, not just their boxes); true without a region.
    public func containsRegion(_ record: PhotoRecord) -> Bool {
        guard containsPlace(id: record.id, location: record.location) else { return false }
        guard hasRegion else { return true }
        guard let location = record.location else { return false }
        return areas.contains { $0.match(location) != nil } || boxes.contains { $0.contains(location) }
    }

    /// The exact place test: inside one of the outlines, or filed under one of the names.
    public func containsPlace(id: String, location: Coordinate?) -> Bool {
        containsPlace(filedUnderPlace: resolution.placeNamedIDs.contains(id), location: location)
    }

    private func containsPlace(filedUnderPlace: Bool, location: Coordinate?) -> Bool {
        guard !resolution.placeAreas.isEmpty, !filedUnderPlace else { return true }
        guard let location else { return false }
        return resolution.placeAreas.contains { $0.match(location) != nil }
    }

    /// The exact tests an index's filters only narrow to: the places, then the areas and boxes.
    public func containsExactly(id: String, location: Coordinate?) -> Bool {
        containsExactly(filedUnderPlace: resolution.placeNamedIDs.contains(id), location: location)
    }

    /// `containsExactly(id:location:)` for a photo known by whether it is filed under one of the place names.
    package func containsExactly(filedUnderPlace: Bool, location: Coordinate?) -> Bool {
        guard containsPlace(filedUnderPlace: filedUnderPlace, location: location) else { return false }
        guard hasRegion else { return true }
        guard let location else { return false }
        return areas.contains { $0.match(location) != nil } || boxes.contains { $0.contains(location) }
    }

    public var hasRegion: Bool { !areas.isEmpty || !boxes.isEmpty }

    /// Filters that can only cancel each other out are refused: together they would read as "no photos".
    public func requireNoConflicts() throws(QueryError) {
        if kinds.contains(.screenshot), excludeScreenshots { throw .conflict(.screenshotsExcluded) }
        if let minimumDuration, let maximumDuration, minimumDuration > maximumDuration { throw .conflict(.durationsCrossed) }
        if alone, people.isEmpty { throw .conflict(.aloneWithoutPeople) }
    }

    /// The pages a query may ask for: every host's paging takes these bounds.
    public static let limits = 1...10_000
    public static let offsets = 0...100_000

    /// Dates in order and no blank word: what every reader of the filters checks, whatever it does with texts and paging.
    package func requireReadableFilters() throws(QueryError) {
        if let from, let to, from >= to { throw .fromNotBeforeTo }
        if words.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { throw .blankWord }
    }

    /// Filters that neither rule each other out nor cannot be read: what a reader of the filters alone, a job or a
    /// scan without texts and paging, asks of a query.
    package func requireValidFilters() throws(QueryError) {
        try requireNoConflicts()
        try requireReadableFilters()
    }

    public func validated() throws(QueryError) -> PhotoQuery {
        try requireNoConflicts()
        guard Self.limits.contains(limit) else { throw .limitOutOfRange(limit) }
        guard Self.offsets.contains(offset) else { throw .offsetOutOfRange(offset) }
        try requireReadableFilters()
        if hybrid, texts.isEmpty || sort != .relevance { throw .hybridWithoutRankedText }
        // An explicit newest or oldest order is a question on its own: the latest photos.
        let empty = !hasSemanticPart && sort == .relevance && !hasRegion && resolution.placeAreas.isEmpty && placeCandidates.isEmpty && from == nil && to == nil && kinds.isEmpty && !favoritesOnly
            && traits.isEmpty && !editedOnly && creators.isEmpty && categories.isEmpty && albums.isEmpty && events.isEmpty && people.isEmpty && places.isEmpty && words.isEmpty && minimumRating == nil && caption == nil
            && hasLocation == nil && minimumDuration == nil && maximumDuration == nil && orientation == nil && sources.isEmpty && !excludeScreenshots
        guard !empty else { throw .empty }
        return self
    }
}

/// Why a query was refused, or a region or an areas file could not be read.
public enum QueryError: Error, Sendable, Hashable {
    /// No text, no image and no filters.
    case empty
    case conflict(Conflict)
    case limitOutOfRange(Int)
    case offsetOutOfRange(Int)
    /// The start date is not before the end date, which is exclusive.
    case fromNotBeforeTo
    /// A word to find in a photo's text is blank.
    case blankWord
    /// Ranking by words too needs search text and relevance order.
    case hybridWithoutRankedText
    /// A point, a box or a radius that cannot be read, and why.
    case invalidRegion(String)
    /// An areas file that cannot be read, and why.
    case invalidAreas(String)

    /// Filters that can only cancel each other out.
    public enum Conflict: Sendable, Hashable, CaseIterable {
        /// Only screenshots, and no screenshots.
        case screenshotsExcluded
        /// A shortest duration above the longest.
        case durationsCrossed
        /// Nobody but the people named, with no people named.
        case aloneWithoutPeople
    }
}

/// What an index worked out when it settled a query: the rows, faces and outlines its filters mean, and what each
/// name was taken for. Set by `SearchIndex.settled` and `PeopleLookup.resolving`; an app reads it.
public struct QueryResolution: Sendable, Hashable {
    /// For each name in `people`, the rows of the photos that person is in, worked out by a
    /// `PeopleLookup` from the faces, what the person said and the names in Photos.
    public package(set) var personRows: [[Int64]]?
    /// The faces of everyone in `people`, worked out with `personRows`.
    public package(set) var personFaces: [Int64]?
    /// Outlines of the places the search names, each named for the place asked: a photo must lie inside one (an AND
    /// with `areas`).
    public package(set) var placeAreas: [Area] = []
    /// Photos filed under a name in `places`, read when names and outlines are mixed: either admits a photo.
    public package(set) var placeNamedIDs: Set<String> = []
    /// What each place name was taken to mean when that is not the name as typed.
    public package(set) var resolvedPlaces: [ResolvedPlace] = []
    /// What every place, person, album and category name was taken for, as typed or not.
    public package(set) var resolvedFilters: [ResolvedFilter] = []

    package init() { }
}

/// A name a filter was given and what the index took it for.
public struct ResolvedFilter: Sendable, Hashable, Codable {
    @frozen public enum Filter: String, Sendable, Hashable, Codable, CaseIterable {
        case place, person, album, category
    }

    public var filter: Filter
    public var asked: String
    /// Places as "Town, Region, Country", a person's name, album titles, or the category's name.
    public var means: [String]
    /// The ids behind `means` where they have one: a person's, or each album's.
    public var ids: [String]?
    /// True when a place name was taken for its real outline, which holds every photo inside it
    /// whatever place it is filed under; nil when it means the places in `means`.
    public var outline: Bool?

    public init(filter: Filter, asked: String, means: [String], ids: [String]? = nil, outline: Bool? = nil) {
        self.filter = filter
        self.asked = asked
        self.means = means
        self.ids = ids
        self.outline = outline
    }
}

/// A place name and the places the index took it to mean.
public struct ResolvedPlace: Sendable, Hashable, Codable {
    public var asked: String
    /// "Town, Region, Country", or a region or country alone.
    public var places: [String]

    public init(asked: String, places: [String]) {
        self.asked = asked
        self.places = places
    }
}
