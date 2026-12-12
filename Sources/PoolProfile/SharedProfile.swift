/// The answers the person approved, in the one form meant to leave the app.
///
/// It holds trait ids, option ids, probabilities and the catalog's version. It holds no photo, no photo id, no
/// face, no place and no date. Inferred probabilities are rounded to 0.05, so the receiver gets a coarse answer
/// and not the scorer's exact number; an inferred yes/no or selection is never 0 or 1. Rounding does not make two
/// apps' copies differ: a person who approves the same answers for two apps gives both the same values.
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
///   "answers": {
///     "pets.dog": { "probability": 0.9, "likelihood": "veryLikely" },
///     "travel.style": { "choice": { "mountains": 0.55, "beach": 0.25, "city": 0.15, "snow": 0, "countryside": 0, "none": 0.05 } },
///     "fitness.activities": { "anyOf": { "cycling": 0.8, "climbing": 0.6 } },
///     "lifestyle.nature": { "level": "often" },
///     "hobbies.live_music": { "unknown": "tooFewPhotos" },
///     "pets.cat": { "probability": 0, "likelihood": "veryUnlikely", "statedByPerson": true }
///   }
/// }
/// ```
public struct SharedProfile: Sendable, Hashable, Codable {
    /// The version of the catalog the trait and option ids belong to: `catalog` in the JSON.
    public let catalogVersion: String
    /// The approved answers by trait id. A trait the person left out is absent.
    public let answers: [String: Answer]

    init(catalogVersion: String, answers: [String: Answer]) {
        self.catalogVersion = catalogVersion
        self.answers = answers
    }

    private enum CodingKeys: String, CodingKey {
        case catalogVersion = "catalog", approvedByPerson, answers
    }

    /// Reads a shared profile back. JSON whose `approvedByPerson` is not true is refused.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Bool.self, forKey: .approvedByPerson) else {
            throw DecodingError.dataCorruptedError(forKey: .approvedByPerson, in: container, debugDescription: "A shared profile is one the person approved.")
        }
        catalogVersion = try container.decode(String.self, forKey: .catalogVersion)
        answers = try container.decode([String: Answer].self, forKey: .answers)
    }

    /// Writes `catalog`, `approvedByPerson` (always true: the value exists only once the person approved it) and `answers`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(catalogVersion, forKey: .catalogVersion)
        try container.encode(true, forKey: .approvedByPerson)
        try container.encode(answers, forKey: .answers)
    }

    /// One approved answer.
    public struct Answer: Sendable, Hashable, Codable {
        /// The answer: rounded when it was inferred, exact when the person stated it.
        public let value: ProfileAnswer
        /// Whether the person stated it themselves in place of what their photos said.
        public let statedByPerson: Bool

        init(_ answer: ProfileAnswer, statedByPerson: Bool) {
            value = statedByPerson ? answer : Rounding.rounded(answer)
            self.statedByPerson = statedByPerson
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case probability, likelihood, choice, anyOf, level, unknown, statedByPerson
        }

        /// Reads one answer. It must hold exactly one of `probability`, `choice`, `anyOf`, `level` and `unknown`,
        /// with every probability from 0 to 1.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let kinds: [CodingKeys] = [.probability, .choice, .anyOf, .level, .unknown]
            guard kinds.count(where: container.contains) == 1 else {
                throw DecodingError.dataCorrupted(.init(codingPath: container.codingPath, debugDescription: "An answer holds exactly one of probability, choice, anyOf, level and unknown."))
            }
            func probabilities(_ key: CodingKeys) throws -> [String: Double] {
                let values = try container.decode([String: Double].self, forKey: key)
                guard values.values.allSatisfy((0...1).contains) else {
                    throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "A probability is from 0 to 1.")
                }
                return values
            }
            statedByPerson = try container.decodeIfPresent(Bool.self, forKey: .statedByPerson) ?? false
            if container.contains(.probability) {
                let probability = try container.decode(Double.self, forKey: .probability)
                guard (0...1).contains(probability) else {
                    throw DecodingError.dataCorruptedError(forKey: .probability, in: container, debugDescription: "A probability is from 0 to 1.")
                }
                value = .probability(probability)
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

        /// Writes the answer under its kind's key, a probability with its `likelihood` word beside it, and
        /// `statedByPerson` only when true.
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
        }
    }
}

/// How an inferred answer is coarsened before it is shared. Its inputs are a draft's answers, which are finite
/// and within 0 to 1 (`ProfileAnswer.fitted(to:)`).
enum Rounding {
    /// Twentieths: 0.05.
    static let steps = 20.0

    static func rounded(_ answer: ProfileAnswer) -> ProfileAnswer {
        switch answer {
        case .probability(let value): .probability(inferred(value))
        case .choice(let choice): .choice(shares(choice))
        case .selection(let selection): .selection(selection.mapValues(inferred))
        case .level, .unknown: answer
        }
    }

    /// The nearest twentieth, kept off 0 and 1: photos never make an answer certain.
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
