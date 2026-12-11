/// The answers the person approved, in the one form meant to leave the app.
///
/// It holds trait ids, option ids, rounded probabilities and the catalog's version. It holds no photo, no photo
/// id, no face, no place and no date. Probabilities are rounded to 0.05, and an inferred one is never 0 or 1, so
/// two apps cannot match one person by comparing exact numbers. `ProfileReview.approved()` makes it.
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
///     "hobbies.live_music": { "unknown": "tooFewPhotos" }
///   }
/// }
/// ```
public struct SharedProfile: Sendable, Hashable, Codable {
    /// The version of the catalog the trait and option ids belong to.
    public let catalog: String
    /// Always true: the value exists only once the person approved it. In the JSON for the receiver's records.
    public let approvedByPerson: Bool
    /// The approved answers by trait id. A trait the person left out is absent.
    public let answers: [String: Answer]

    init(catalog: String, answers: [String: Answer]) {
        self.catalog = catalog
        self.approvedByPerson = true
        self.answers = answers
    }

    /// One approved answer.
    public struct Answer: Sendable, Hashable, Codable {
        /// The answer, rounded.
        public let value: ProfileAnswer
        /// Whether the person stated it themselves in place of what their photos said.
        public let statedByPerson: Bool

        init(_ answer: ProfileAnswer, statedByPerson: Bool) {
            value = statedByPerson ? answer : Rounding.rounded(answer)
            self.statedByPerson = statedByPerson
        }

        private enum CodingKeys: String, CodingKey {
            case probability, likelihood, choice, anyOf, level, unknown, statedByPerson
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            statedByPerson = try container.decodeIfPresent(Bool.self, forKey: .statedByPerson) ?? false
            if let probability = try container.decodeIfPresent(Double.self, forKey: .probability) {
                value = .probability(probability)
            } else if let choice = try container.decodeIfPresent([String: Double].self, forKey: .choice) {
                value = .choice(choice)
            } else if let selection = try container.decodeIfPresent([String: Double].self, forKey: .anyOf) {
                value = .selection(selection)
            } else if let level = try container.decodeIfPresent(String.self, forKey: .level) {
                value = .level(level)
            } else {
                value = .unknown(try container.decode(ProfileUnknown.self, forKey: .unknown))
            }
        }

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

/// How an inferred answer is coarsened before it is shared.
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
        let left = Int(steps) - units.values.reduce(0, +)
        let byRemainder = scaled.keys.sorted { a, b in
            let (ra, rb) = (scaled[a]! - Double(units[a]!), scaled[b]! - Double(units[b]!))
            return ra == rb ? a < b : ra > rb
        }
        for key in byRemainder.prefix(left) { units[key]! += 1 }
        return units.mapValues { Double($0) / steps }
    }
}
