/// What the photos say about one trait.
public enum ProfileAnswer: Sendable, Hashable {
    /// The probability, 0 to 1, that a `yesNo` trait holds. `likelihood` gives it as a word.
    case probability(Double)
    /// A `oneOf` trait: a probability per option id and one under `ProfileAnswer.noneKey`, adding up to 1.
    case choice([String: Double])
    /// An `anyOf` trait: a probability per option id, each on its own. An option left out is not likely.
    case selection([String: Double])
    /// A `level` trait: the id of the level.
    case level(String)
    /// The photos do not answer, and why. Never a low probability standing in for "not known".
    case unknown(ProfileUnknown)

    /// The key a `choice` holds for "none of the options".
    public static let noneKey = "none"

    /// A `probability` answer as a word; nil for every other kind.
    public var likelihood: ProfileLikelihood? {
        guard case .probability(let value) = self else { return nil }
        return ProfileLikelihood(value)
    }

    /// The answer as `trait` can hold it: probabilities finite and within 0 to 1, only the trait's own option ids
    /// as keys, a choice with every option and `noneKey`. An answer of another kind, a level the trait does not
    /// have, or a choice with nothing in it is `unknown(.noEvidence)`: nothing but the catalog's ids is ever shared.
    func fitted(to trait: ProfileTrait) -> ProfileAnswer {
        let ids = trait.kind.options.map(\.id)
        func clean(_ value: Double) -> Double { value.isFinite ? min(max(value, 0), 1) : 0 }
        switch (self, trait.kind) {
        case (.unknown, _):
            return self
        case (.probability(let value), .yesNo):
            return value.isNaN ? .unknown(.noEvidence) : .probability(clean(value))
        case (.choice(let choice), .oneOf):
            let fitted = Dictionary(uniqueKeysWithValues: (ids + [Self.noneKey]).map { ($0, clean(choice[$0] ?? 0)) })
            return fitted.values.contains { $0 > 0 } ? .choice(fitted) : .unknown(.noEvidence)
        case (.selection(let selection), .anyOf):
            return .selection(Dictionary(uniqueKeysWithValues: ids.compactMap { id in selection[id].map { (id, clean($0)) } }))
        case (.level(let level), .level):
            return ids.contains(level) ? self : .unknown(.noEvidence)
        default:
            return .unknown(.noEvidence)
        }
    }
}

/// A probability as one of five words, for a screen and for code that branches on how sure the answer is.
@frozen public enum ProfileLikelihood: String, Sendable, Hashable, Codable, CaseIterable {
    /// Up to 0.1.
    case veryUnlikely
    /// Over 0.1, up to 0.35.
    case unlikely
    /// Over 0.35, under 0.65.
    case uncertain
    /// From 0.65, under 0.9.
    case likely
    /// From 0.9.
    case veryLikely

    /// The word for `probability`, by the bounds each case names.
    public init(_ probability: Double) {
        self = switch probability {
        case ...0.1: .veryUnlikely
        case ...0.35: .unlikely
        case ..<0.65: .uncertain
        case ..<0.9: .likely
        default: .veryLikely
        }
    }
}

/// Why a trait has no answer.
public enum ProfileUnknown: String, Sendable, Hashable, Codable, CaseIterable {
    /// Too little of the library is indexed yet for this trait: ask again after indexing.
    case stillIndexing
    /// The person's own photos cover too few days to say anything.
    case tooFewPhotos
    /// The trait reads the country of a photo, and the photos carry no location.
    case needsLocation
    /// Nothing in the photos points either way, and for this trait a lack of photos is not a "no".
    case noEvidence
}
