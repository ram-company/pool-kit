/// One thing a profile says about the person, from the fixed list in `ProfileCatalog`.
///
/// A trait is made only by the catalog: an app picks from `ProfileCatalog.current.traits`, the constants on this type,
/// or `ProfileCatalog.trait(_:)` for an id held as text. Nothing outside the catalog can be read.
public struct ProfileTrait: Sendable, Hashable, Identifiable {
    /// The trait's stable name, such as `pets.dog`: the key of its value in a `SharedProfile`.
    public let id: String
    /// The shape of its value.
    public let kind: Kind
    /// The trait as a short English label for a card: "Has a dog".
    public let title: String
    /// Whether it is a fact read from the photo files or inferred from what the photos show.
    public let group: ProfileGroup
    /// Whether its value reads the country a photo was taken in. Without location on the photos it is
    /// `ProfileUnknown.needsLocation`. Nothing finer than the country is read, and no country is ever shared.
    public let needsLocation: Bool

    init(_ id: String, _ kind: Kind, _ title: String, group: ProfileGroup = .inferred, needsLocation: Bool = false) {
        self.id = id
        self.group = group
        self.kind = kind
        self.title = title
        self.needsLocation = needsLocation
    }

    /// The shape of a trait's value.
    public enum Kind: Sendable, Hashable {
        /// One probability that the statement holds.
        case yesNo
        /// One of the options, or none of them: probabilities that add up to 1, `ProfileValue.noneKey` among them.
        case oneOf([Option])
        /// Any number of the options, each with its own probability.
        case anyOf([Option])
        /// One level of an ordered scale, lowest first.
        case level([Option])

        /// The options a value of this kind may name; empty for `yesNo`.
        public var options: [Option] {
            switch self {
            case .yesNo: []
            case .oneOf(let options), .anyOf(let options), .level(let options): options
            }
        }
    }

    /// One thing a trait's value may name.
    public struct Option: Sendable, Hashable, Identifiable {
        /// Its stable name, such as `mountains`: a key in a `SharedProfile`.
        public let id: String
        /// The option in English, for a card.
        public let title: String

        init(_ id: String, _ title: String) {
            self.id = id
            self.title = title
        }
    }
}

/// Where a trait's value comes from. A screen and the shared JSON keep the two apart.
@frozen public enum ProfileGroup: String, Sendable, Hashable, Codable, CaseIterable {
    /// Read from what the photo files record, as it is: a count, a date. No trait of this catalog is one.
    case facts
    /// Estimated: from what the photos show, by scorers over the index's vectors, or from the countries the files
    /// record (`travelsAbroad`).
    case inferred
}
