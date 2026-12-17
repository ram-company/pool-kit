/// The app's own items held against the person's photos: read it on the device, at once, to order a catalog or
/// to fill in the app's own form in advance. Nobody is asked anything to make it. Like a `PhotoProfile` it cannot
/// be encoded; only when any of it is to leave the phone does it go through a `FitReview`, where the person
/// approves a `SharedFit`.
///
/// As with a profile, the types keep fits from being encoded except through `FitReview.approved()`; they do not
/// show that the person saw anything.
public struct PhotoFit: Sendable, Hashable {
    /// One entry per item, best fit first; items of equal fit keep the order they were given in.
    public let entries: [Entry]
    /// Why nothing could be said, when nothing could: every entry is then `unsure`, in the order given.
    public let unknown: ProfileUnknown?
    /// How much of the last two years is indexed, 0 to 1: under 1, indexing goes on and the fits may still move.
    public let coverage: Double

    /// One item's fit.
    public struct Entry: Sendable, Hashable, Identifiable {
        /// The item's id.
        public let id: String
        /// From 0 to 1: 0.25 and under, the photos show nothing like it; 0.75 and over, they show it on many days.
        public let fit: Double

        /// The fit as a word.
        public var level: FitLevel { FitLevel(fit: fit) }

        /// An entry for a preview or a test; `fit` is brought into 0 to 1.
        public init(id: String, fit: Double) {
            self.id = id
            self.fit = fit.isFinite ? min(max(fit, 0), 1) : 0.5
        }
    }

    /// Fits for a preview or a test: `PhotoIndex.fit(of:)` makes the ones read from the person's photos.
    /// An item given twice keeps its first entry.
    public init(entries: [Entry], unknown: ProfileUnknown? = nil, coverage: Double = 1) {
        var seen = Set<String>()
        let unique = entries.filter { seen.insert($0.id).inserted }
        self.unknown = unknown
        self.coverage = coverage.isFinite ? min(max(coverage, 0), 1) : 0
        self.entries = unknown == nil
            ? unique.enumerated().sorted { ($1.element.fit, $0.offset) < ($0.element.fit, $1.offset) }.map(\.element)
            : unique.map { Entry(id: $0.id, fit: 0.5) }
    }

    /// The ids of the items that fit, best first: the options of the app's own form to select in advance.
    public var likely: [String] {
        entries.filter { $0.level == .likely }.map(\.id)
    }
}

/// Fits on their way off the phone: each item shown to the person, theirs to leave out.
public struct FitReview: Sendable, Hashable {
    /// One item per entry of the fits, in their order.
    public private(set) var items: [Item]

    /// One item as the person sees it.
    public struct Item: Sendable, Hashable, Identifiable {
        /// The item's id.
        public let id: String
        /// What the photos said.
        public let fit: Double
        /// Whether the item goes into what is shared.
        public fileprivate(set) var isShared = true
        /// The fit as a word, as it is shared: of the rounded fit.
        public var level: FitLevel { FitLevel(fit: Rounding.inferred(fit)) }
    }

    /// A review of everything in `fit`, each item shared.
    public init(_ fit: PhotoFit) {
        items = fit.entries.map { Item(id: $0.id, fit: $0.fit) }
    }

    /// Leaves the item out of what is shared, or puts it back. False when the review has no such item.
    @discardableResult public mutating func setShared(_ isShared: Bool, for id: String) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        items[index].isShared = isShared
        return true
    }

    /// What the person approved: the shared items in order, each fit rounded. Call it from the person's tap on
    /// the button that shares.
    public func approved() -> SharedFit {
        SharedFit(items: items.filter(\.isShared).map { SharedFit.Item(id: $0.id, fit: Rounding.inferred($0.fit)) })
    }
}

/// The fits the person approved, in the one form meant to leave the app: the app's own item ids, each with a fit
/// rounded to 0.05 and its word, best first. No photo and nothing else about the person.
public struct SharedFit: Sendable, Hashable, Codable {
    /// The approved items, best fit first.
    public let items: [Item]

    /// One approved item.
    public struct Item: Sendable, Hashable, Codable {
        /// The item's id.
        public let id: String
        /// From 0.05 to 0.95 as `FitReview.approved()` makes it; decoding accepts 0 to 1.
        public let fit: Double
        /// The fit as a word.
        public let level: FitLevel

        init(id: String, fit: Double) {
            self.id = id
            self.fit = fit
            level = FitLevel(fit: fit)
        }

        private enum CodingKeys: String, CodingKey { case id, fit, level }

        /// Reads one item back; its fit must be from 0 to 1, and its word is the fit's.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let fit = try container.decode(Double.self, forKey: .fit)
            guard (0...1).contains(fit) else {
                throw DecodingError.dataCorruptedError(forKey: .fit, in: container, debugDescription: "A fit is from 0 to 1.")
            }
            self.init(id: try container.decode(String.self, forKey: .id), fit: fit)
        }
    }

    init(items: [Item]) {
        self.items = items
    }

    private enum CodingKeys: String, CodingKey { case approvedByPerson, items }

    /// Reads shared fits back. JSON whose `approvedByPerson` is not true is refused.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Bool.self, forKey: .approvedByPerson) else {
            throw DecodingError.dataCorruptedError(forKey: .approvedByPerson, in: container, debugDescription: "Shared fits are ones the person approved.")
        }
        items = try container.decode([Item].self, forKey: .items)
    }

    /// Writes `approvedByPerson` (always true) and `items`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(true, forKey: .approvedByPerson)
        try container.encode(items, forKey: .items)
    }
}
