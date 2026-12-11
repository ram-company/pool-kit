/// One question the profile answers about the person, from the fixed list in `ProfileCatalog`.
///
/// A trait is made only by the catalog: an app picks from `ProfileCatalog.current.traits`, the constants on this type,
/// or `ProfileCatalog.trait(_:)` for an id held as text. Nothing outside the catalog can be asked.
public struct ProfileTrait: Sendable, Hashable, Identifiable {
    /// The trait's stable name, such as `pets.dog`: the key of its answer in a `SharedProfile`.
    public let id: String
    /// The shape of its answer.
    public let kind: Kind
    /// The trait as a short English statement for a review screen: "Has a dog".
    public let title: String
    /// Whether its answer reads the country a photo was taken in. Without location on the photos it is
    /// `ProfileUnknown.needsLocation`. Nothing finer than the country is read, and no country is ever shared.
    public let needsLocation: Bool

    init(_ id: String, _ kind: Kind, _ title: String, needsLocation: Bool = false) {
        self.id = id
        self.kind = kind
        self.title = title
        self.needsLocation = needsLocation
    }

    /// The shape of a trait's answer.
    public enum Kind: Sendable, Hashable {
        /// One probability that the statement holds.
        case yesNo
        /// One of the options, or none of them: probabilities that add up to 1, `ProfileAnswer.noneKey` among them.
        case oneOf([Option])
        /// Any number of the options, each with its own probability.
        case anyOf([Option])
        /// One level of an ordered scale, lowest first.
        case level([Option])

        /// The options an answer of this kind may name; empty for `yesNo`.
        public var options: [Option] {
            switch self {
            case .yesNo: []
            case .oneOf(let options), .anyOf(let options), .level(let options): options
            }
        }
    }

    /// One thing a trait's answer may name.
    public struct Option: Sendable, Hashable, Identifiable {
        /// Its stable name, such as `mountains`: a key in a `SharedProfile`.
        public let id: String
        /// The option in English, for a review screen.
        public let title: String

        init(_ id: String, _ title: String) {
            self.id = id
            self.title = title
        }
    }
}
