public import Foundation
public import PoolSources

/// Which half of the world a season is read in.
@frozen public enum Hemisphere: String, Sendable, Hashable, Codable, CaseIterable {
    case northern, southern
}

/// Everything a reading depends on besides the text: injected, never read from globals.
public struct InterpretationContext: Sendable {
    public var now: Date
    /// Time zone, locale (weekend days) and first weekday all come from this calendar. Dates are read on the
    /// Gregorian calendar whatever its identifier: years, months and "last month" are Gregorian ones.
    public var calendar: Calendar
    /// Where seasons are read when the text names no place in the other hemisphere.
    public var hemisphere: Hemisphere

    public init(now: Date, calendar: Calendar, hemisphere: Hemisphere) {
        self.now = now
        self.calendar = calendar
        self.hemisphere = hemisphere
    }
}

/// The names an index knows. Only these can become place or person candidates.
@_spi(PoolCLI) public struct QueryVocabulary: Sendable, Hashable {
    public struct Place: Sendable, Hashable {
        /// What a candidate carries, and what `PhotoQuery.places` is given when it is accepted.
        public var name: String
        public var aliases: [String]
        public var hemisphere: Hemisphere?

        public init(name: String, aliases: [String] = [], hemisphere: Hemisphere? = nil) {
            self.name = name
            self.aliases = aliases
            self.hemisphere = hemisphere
        }
    }

    public struct Person: Sendable, Hashable {
        /// What a candidate carries, and what `PhotoQuery.people` is given when it is accepted.
        public var id: String
        public var aliases: [String]

        public init(id: String, aliases: [String] = []) {
            self.id = id
            self.aliases = aliases
        }
    }

    public var places: [Place]
    public var people: [Person]
    /// Whether the host can resolve `me`, the library's owner.
    public var supportsMe: Bool
    /// Category ids the index classifies (receipt, document…).
    public var categories: Set<String>

    public init(places: [Place] = [], people: [Person] = [], supportsMe: Bool = false, categories: Set<String> = []) {
        self.places = places
        self.people = people
        self.supportsMe = supportsMe
        self.categories = categories
    }
}

/// One thing a search text may mean, tied to the exact characters it was read from.
public struct Candidate: Sendable, Hashable, Identifiable {
    @frozen public enum Payload: Sendable, Hashable {
        /// Half-open: `to` is the first instant not included.
        case dates(from: Date?, to: Date?)
        case place(String)
        case person(String)
        case kind(PhotoKind)
        case trait(PhotoTraits)
        case textInPhoto([String])
        case favorites
        case excludeScreenshots
        case excludedText(String)
        case sort(PhotoQuery.Sort)
        case category(String)
        /// A negated or "or"-joined clause no filter can express. Accepting it filters nothing;
        /// it only keeps its words out of the visual text, where the encoder would read them as positive.
        case unsupported(String)
    }

    @frozen public enum Confidence: String, Sendable, Hashable, Codable, CaseIterable {
        case certain, suggested
    }

    /// Why a candidate is only a suggestion, or `certain`.
    public enum Reason: String, Sendable, Hashable, Codable, CaseIterable {
        case certain, homonym, fuzzy, bareNumber, noCue, direction, possessive, alternatives, subjectPhrase,
            quotedWithoutCue, weakCue, needsVisualText, hemisphere, classifier, followedByName, coordination,
            negationScope, conflicting, recurring
        /// The rules are sure, but too few such readings were measured to offer it as already chosen.
        case notMeasured
        /// The host cannot search by it.
        case notSearchable
        /// The index has not read it for every photo yet, so it would hide photos it has not read.
        case incompleteIndex
    }

    /// Local to one `Interpretation`.
    public let id: Int
    /// The characters in `Interpretation.text` this was read from, cue words included.
    public let range: Range<String.Index>
    public let payload: Payload
    public let confidence: Confidence
    public let reason: Reason
    /// Readings that exclude each other share a group: at most one of them is applied.
    public let group: Int?
    /// Whether accepting it takes its words out of the visual text (categories and holiday names stay).
    public let removesText: Bool

    public init(id: Int, range: Range<String.Index>, payload: Payload, confidence: Confidence, reason: Reason, group: Int?, removesText: Bool) {
        self.id = id
        self.range = range
        self.payload = payload
        self.confidence = confidence
        self.reason = reason
        self.group = group
        self.removesText = removesText
    }
}

/// An immutable reading of one search text: the text as typed and every candidate found in it.
public struct Interpretation: Sendable, Hashable {
    /// A piece of the text as the reader split it, which the visual text is put back together from.
    public struct Segment: Sendable, Hashable {
        @frozen public enum Role: Sendable, Hashable {
            /// Describes the picture.
            case word
            /// Kept between words but trimmed from the ends: punctuation, articles, small words, commands.
            case edge
            /// Never visual text once anything is accepted: media nouns and quote marks.
            case dropped
        }

        public let range: Range<String.Index>
        /// The characters as they join the visual text (a possessive's ending left out).
        public let text: String
        public let role: Role

        public init(range: Range<String.Index>, text: String, role: Role) {
            self.range = range
            self.text = text
            self.role = role
        }
    }

    public let text: String
    public let candidates: [Candidate]
    let segments: [Segment]

    public init(text: String, candidates: [Candidate], segments: [Segment]) {
        self.text = text
        self.candidates = candidates
        self.segments = segments
    }

    /// The text understood as nothing: every projection searches it as typed.
    public init(literal text: String) {
        self.init(text: text, candidates: [], segments: [])
    }

    /// The candidates certain enough to offer as already chosen.
    public var certain: Set<Candidate.ID> { Set(candidates.filter { $0.confidence == .certain }.map(\.id)) }

    public func candidate(_ id: Candidate.ID) -> Candidate? { candidates.first { $0.id == id } }

    /// The same reading with each certain candidate that `reason` gives a reason for offered as a suggestion instead.
    public func suggesting(_ reason: (Candidate) -> Candidate.Reason?) -> Interpretation {
        Interpretation(text: text, candidates: candidates.map { c in
            guard c.confidence == .certain, let why = reason(c) else { return c }
            return Candidate(id: c.id, range: c.range, payload: c.payload, confidence: .suggested, reason: why, group: c.group, removesText: c.removesText)
        }, segments: segments)
    }

    /// A candidate's characters as UTF-16 offsets into `text`, half-open, for hosts that highlight in NSString or JavaScript terms.
    /// The bounds fall on the candidate's own characters, so they never split a grapheme.
    public func utf16Range(of candidate: Candidate) -> Range<Int> {
        let lower = text.utf16.distance(from: text.startIndex, to: candidate.range.lowerBound)
        return lower..<(lower + text.utf16.distance(from: candidate.range.lowerBound, to: candidate.range.upperBound))
    }

    /// The query that runs with `accepted` candidates applied: their filters, and the visual text with every
    /// unaccepted span left where it was typed. With nothing accepted it searches the text as typed.
    public func query(accepting accepted: Set<Candidate.ID>) -> PhotoQuery { projection(accepting: accepted).query }

    /// The query, its visual text, and the candidates that took effect after at most one per group was kept
    /// and filters that cancel each other out were dropped.
    package func projection(accepting accepted: Set<Candidate.ID>) -> (query: PhotoQuery, visualText: String, accepted: [Candidate.ID]) {
        var taken: [Candidate] = []
        var groups: Set<Int> = []
        for c in candidates where accepted.contains(c.id) {
            if let g = c.group { guard groups.insert(g).inserted else { continue } }
            taken.append(c)
        }
        var q = PhotoQuery()
        var fromBound: Date?, toBound: Date?
        var sort: PhotoQuery.Sort?
        for c in taken {
            switch c.payload {
            case .dates(let f, let t):
                if let f { fromBound = max(fromBound ?? f, f) }
                if let t { toBound = min(toBound ?? t, t) }
            case .place(let p): q.places.insert(p)
            case .person(let p): q.people.insert(p)
            case .kind(let k): q.kinds.insert(k)
            case .trait(let t): q.traits.formUnion(t)
            case .textInPhoto(let w): q.words.formUnion(w)
            case .favorites: q.favoritesOnly = true
            case .excludeScreenshots: q.excludeScreenshots = true
            case .excludedText(let t): q.excludedTexts.append(t)
            case .sort(let s): sort = s
            case .category(let c): q.categories.insert(c)
            case .unsupported: break
            }
        }
        if let f = fromBound, let t = toBound, f >= t {
            fromBound = nil
            toBound = nil
            taken.removeAll { if case .dates = $0.payload { true } else { false } }
        }
        if q.kinds.contains(.screenshot), q.excludeScreenshots {
            q.excludeScreenshots = false
            taken.removeAll { $0.payload == .excludeScreenshots }
        }
        q.from = fromBound
        q.to = toBound
        if let sort { q.sort = sort }
        let hasFilters = fromBound != nil || toBound != nil || !q.places.isEmpty || !q.people.isEmpty || !q.kinds.isEmpty || !q.traits.isEmpty
            || !q.words.isEmpty || q.favoritesOnly || q.excludeScreenshots || !q.excludedTexts.isEmpty || sort != nil || !q.categories.isEmpty
        var visual = text
        let removing = taken.filter(\.removesText).map(\.range)
        if !removing.isEmpty {
            visual = visualText(removing: removing)
            if visual.isEmpty, !hasFilters { visual = text }
        }
        q.texts = visual.isEmpty ? [] : [visual]
        return (q, visual, taken.map(\.id))
    }

    /// The text without the removed ranges, media nouns and quote marks, and with no small words at its ends.
    func visualText(removing ranges: [Range<String.Index>]) -> String {
        var kept = segments.filter { s in s.role != .dropped && !ranges.contains { $0.overlaps(s.range) } }
        while let f = kept.first, f.role == .edge { kept.removeFirst() }
        while let l = kept.last, l.role == .edge { kept.removeLast() }
        return kept.map(\.text).joined(separator: " ")
    }
}

/// Reads one search text into candidates a host shows, and the person accepts or not.
@_spi(PoolCLI) public protocol QueryInterpreting: Sendable {
    func interpret(_ text: String, in context: InterpretationContext) -> Interpretation
}
