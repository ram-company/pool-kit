/// What the photos say about one trait.
public enum ProfileAnswer: Sendable, Hashable {
    /// The probability, 0 to 1, that a `yesNo` trait holds. `likelihood` gives it as a word.
    case probability(Double)
    /// A `oneOf` trait: a probability per option id and one under `ProfileAnswer.none`, adding up to 1.
    case choice([String: Double])
    /// An `anyOf` trait: a probability per option id, each on its own. An option left out is not likely.
    case selection([String: Double])
    /// A `level` trait: the id of the level.
    case level(String)
    /// The photos do not answer, and why. Never a low probability standing in for "not known".
    case unknown(ProfileUnknown)

    /// The key a `choice` holds for "none of the options".
    public static let none = "none"

    /// A `probability` answer as a word; nil for every other kind.
    public var likelihood: ProfileLikelihood? {
        guard case .probability(let value) = self else { return nil }
        return ProfileLikelihood(value)
    }
}

/// A probability as one of five words, for a screen and for code that branches on how sure the answer is.
@frozen public enum ProfileLikelihood: String, Sendable, Hashable, Codable, CaseIterable {
    case veryUnlikely, unlikely, uncertain, likely, veryLikely

    /// Up to 0.1 very unlikely, up to 0.35 unlikely, under 0.65 uncertain, under 0.9 likely, then very likely.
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
