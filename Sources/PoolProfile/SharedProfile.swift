/// What the person approved, in the one form meant to leave the app.
///
/// It holds trait ids, option ids, probabilities and the catalog's version, in two groups: `facts`, read from the
/// photo files, and `inferred`, estimated from them or from what the photos show; this catalog has no fact. It holds no photo, no photo id, no face, no place
/// and no date. Inferred probabilities are rounded to 0.05, so the receiver gets a coarse value and not the
/// scorer's exact number; an inferred yes/no or selection is never 0 or 1. Rounding does not make two apps' copies
/// differ: a person who approves the same values for two apps gives both the same.
///
/// `ProfileReview.approved()` makes it on the device. Decoding reads one back, in the app or on its server, and
/// refuses JSON that does not have this shape.
///
/// As JSON:
///
/// ```json
/// {
///   "catalog": "2026.1",
///   "approvedByPerson": true,
///   "facts": {},
///   "inferred": {
///     "travel.abroad": { "probability": 0.95, "likelihood": "veryLikely" },
///     "pets.dog": { "probability": 0.9, "likelihood": "veryLikely" },
///     "travel.style": { "choice": { "mountains": 0.55, "beach": 0.25, "city": 0.15, "snow": 0, "countryside": 0, "none": 0.05 } },
///     "fitness.activities": { "anyOf": { "cycling": 0.8, "running": 0.6 } },
///     "lifestyle.nature": { "level": "often", "coverage": 0.4 },
///     "hobbies.live_music": { "unknown": "tooFewPhotos" },
///     "pets.cat": { "probability": 0, "likelihood": "veryUnlikely", "statedByPerson": true }
///   }
/// }
/// ```
public struct SharedProfile: Sendable, Hashable, Codable {
    /// The version of the catalog the trait and option ids belong to: `catalog` in the JSON.
    public let catalogVersion: String
    /// The approved values read from the photo files, by trait id. A trait the person left out is absent.
    public let facts: [String: Entry]
    /// The approved values inferred from what the photos show, by trait id.
    public let inferred: [String: Entry]

    /// Both groups by trait id.
    public var values: [String: Entry] { facts.merging(inferred) { fact, _ in fact } }

    init(catalogVersion: String, entries: [(trait: ProfileTrait, entry: Entry)]) {
        self.catalogVersion = catalogVersion
        func group(_ group: ProfileGroup) -> [String: Entry] {
            Dictionary(entries.filter { $0.trait.group == group }.map { ($0.trait.id, $0.entry) }) { first, _ in first }
        }
        (facts, inferred) = (group(.facts), group(.inferred))
    }

    private enum CodingKeys: String, CodingKey {
        case catalogVersion = "catalog", approvedByPerson, facts, inferred
    }

    /// Reads a shared profile back. JSON whose `approvedByPerson` is not true is refused, and so is a trait in
    /// both groups or, for this build's catalog, in the wrong one.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Bool.self, forKey: .approvedByPerson) else {
            throw DecodingError.dataCorruptedError(forKey: .approvedByPerson, in: container, debugDescription: "A shared profile is one the person approved.")
        }
        catalogVersion = try container.decode(String.self, forKey: .catalogVersion)
        facts = try container.decode([String: Entry].self, forKey: .facts)
        inferred = try container.decode([String: Entry].self, forKey: .inferred)
        let current = catalogVersion == ProfileCatalog.current.version ? ProfileCatalog.current : nil
        let misplaced = facts.keys.first { inferred[$0] != nil || current?.trait($0)?.group == .inferred }
            ?? inferred.keys.first { current?.trait($0)?.group == .facts }
        if let misplaced {
            throw DecodingError.dataCorruptedError(forKey: .facts, in: container, debugDescription: "\(misplaced) is in the wrong group, or in both.")
        }
    }

    /// Writes `catalog`, `approvedByPerson` (always true: the value exists only once the person approved it),
    /// `facts` and `inferred`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(catalogVersion, forKey: .catalogVersion)
        try container.encode(true, forKey: .approvedByPerson)
        try container.encode(facts, forKey: .facts)
        try container.encode(inferred, forKey: .inferred)
    }

    /// One approved value.
    public struct Entry: Sendable, Hashable, Codable {
        /// The value: rounded when it was inferred, exact when the person stated it.
        public let value: ProfileValue
        /// Whether the person stated it themselves in place of what their photos said.
        public let statedByPerson: Bool
        /// How much of the trait's time window was indexed when it was read, rounded down to 0.05; 1 for a value
        /// the person stated. In the JSON only when under 1.
        public let coverage: Double

        init(_ value: ProfileValue, statedByPerson: Bool, coverage: Double = 1) {
            self.value = statedByPerson ? value : Rounding.rounded(value)
            self.statedByPerson = statedByPerson
            self.coverage = statedByPerson ? 1 : (min(max(coverage, 0), 1) * Rounding.steps).rounded(.down) / Rounding.steps
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case probability, likelihood, choice, anyOf, level, unknown, statedByPerson, coverage
        }

        /// Reads one value. It must hold exactly one of `probability`, `choice`, `anyOf`, `level` and `unknown`,
        /// with every probability and its coverage from 0 to 1.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let kinds: [CodingKeys] = [.probability, .choice, .anyOf, .level, .unknown]
            guard kinds.count(where: container.contains) == 1 else {
                throw DecodingError.dataCorrupted(.init(codingPath: container.codingPath, debugDescription: "A value holds exactly one of probability, choice, anyOf, level and unknown."))
            }
            func probabilities(_ key: CodingKeys) throws -> [String: Double] {
                let values = try container.decode([String: Double].self, forKey: key)
                guard values.values.allSatisfy((0...1).contains) else {
                    throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "A probability is from 0 to 1.")
                }
                return values
            }
            func unit(_ key: CodingKeys) throws -> Double {
                let number = try container.decode(Double.self, forKey: key)
                guard (0...1).contains(number) else {
                    throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "\(key.rawValue) is from 0 to 1.")
                }
                return number
            }
            statedByPerson = try container.decodeIfPresent(Bool.self, forKey: .statedByPerson) ?? false
            coverage = container.contains(.coverage) ? try unit(.coverage) : 1
            if container.contains(.probability) {
                value = .probability(try unit(.probability))
            } else if container.contains(.choice) {
                value = .choice(try probabilities(.choice))
            } else if container.contains(.anyOf) {
                value = .selection(try probabilities(.anyOf))
            } else if container.contains(.level) {
                value = .level(try container.decode(String.self, forKey: .level))
            } else {
                value = .unknown(try container.decode(ProfileUnknown.self, forKey: .unknown))
            }
        }

        /// Writes the value under its kind's key, a probability with its `likelihood` word beside it,
        /// `statedByPerson` only when true and `coverage` only when under 1.
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch value {
            case .probability(let probability):
                try container.encode(probability, forKey: .probability)
                try container.encode(ProfileLikelihood(probability), forKey: .likelihood)
            case .choice(let choice): try container.encode(choice, forKey: .choice)
            case .selection(let selection): try container.encode(selection, forKey: .anyOf)
            case .level(let level): try container.encode(level, forKey: .level)
            case .unknown(let reason): try container.encode(reason, forKey: .unknown)
            }
            if statedByPerson { try container.encode(true, forKey: .statedByPerson) }
            if coverage < 1 { try container.encode(coverage, forKey: .coverage) }
        }
    }
}

/// How an inferred value is coarsened before it is shared. Its inputs are a profile's values, which are finite
/// and within 0 to 1 (`ProfileValue.fitted(to:)`).
enum Rounding {
    /// Twentieths: 0.05.
    static let steps = 20.0

    static func rounded(_ value: ProfileValue) -> ProfileValue {
        switch value {
        case .probability(let value): .probability(inferred(value))
        case .choice(let choice): .choice(shares(choice))
        case .selection(let selection): .selection(selection.mapValues(inferred))
        case .level, .unknown: value
        }
    }

    /// The nearest twentieth, kept off 0 and 1: photos never make a value certain.
    static func inferred(_ value: Double) -> Double {
        min(max((value * steps).rounded(), 1), steps - 1) / steps
    }

    /// Twentieths that still add up to 1: each share rounded down, the twentieths left over going to the
    /// largest remainders, ties by key so the result does not depend on the dictionary's order.
    static func shares(_ choice: [String: Double]) -> [String: Double] {
        let total = choice.values.reduce(0, +)
        guard total > 0 else { return choice }
        let scaled = choice.mapValues { $0 / total * steps }
        var units = scaled.mapValues { Int($0.rounded(.down)) }
        let left = max(Int(steps) - units.values.reduce(0, +), 0)
        let byRemainder = scaled.keys.sorted { a, b in
            let (ra, rb) = (scaled[a]! - Double(units[a]!), scaled[b]! - Double(units[b]!))
            return ra == rb ? a < b : ra > rb
        }
        for key in byRemainder.prefix(left) { units[key]! += 1 }
        return units.mapValues { Double($0) / steps }
    }
}
