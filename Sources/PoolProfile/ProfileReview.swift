/// A profile on its way off the phone: every value shown to the person, each one theirs to correct or leave out.
///
/// An app that only uses the profile on the device needs none of this. To send any of it, make a review from the
/// profile, bind a screen to `items`, and call `approved()` when the person taps the button that shares.
/// `approved()` is the only thing that makes a `SharedProfile` from the person's photos, so calling it without
/// having shown the values tells the receiver the person agreed to something they never saw.
///
/// What the types hold and what they do not: no profile can be encoded except through `approved()`, and what it
/// encodes holds no photo. They cannot tell whether a screen was shown or a button tapped. Every trait starts as
/// shared, and `approved()` writes `approvedByPerson` whenever it is called. Consent is the app's to obtain; this is
/// the place to obtain it, not proof that it was.
public struct ProfileReview: Sendable, Hashable {
    /// The version of the catalog the values come from.
    public let catalogVersion: String
    /// One item per trait of the profile, in its order.
    public private(set) var items: [Item]

    /// One trait as the person sees it.
    public struct Item: Sendable, Hashable, Identifiable {
        /// The trait.
        public let trait: ProfileTrait
        /// What the photos said.
        public let fromPhotos: ProfileValue
        /// How much of the trait's time window was indexed when the profile was read, 0 to 1.
        public let coverage: Double
        /// What the person said instead, when they corrected it.
        public fileprivate(set) var stated: ProfileStatement?
        /// Whether the trait goes into the shared profile. The person turns it off to keep it to themselves.
        public fileprivate(set) var isShared = true
        /// Ids of the person's photos behind the value from their photos, for thumbnails.
        public let examples: [String]

        /// The trait's id.
        public var id: String { trait.id }

        /// The value as it would be shared: the person's when they stated one, else the one from their photos, rounded.
        public var value: ProfileValue { stated?.value(for: trait) ?? Rounding.rounded(fromPhotos) }
        /// That value in a few English words for a card.
        public var label: String { value.label(for: trait) }
    }

    /// A review of everything in `profile`, each trait shared and none corrected.
    public init(_ profile: PhotoProfile) {
        catalogVersion = profile.catalogVersion
        items = profile.entries.map { Item(trait: $0.trait, fromPhotos: $0.value, coverage: $0.coverage, examples: $0.examples) }
    }

    /// Leaves `trait` out of the shared profile, or puts it back. False when the review has no such trait.
    @discardableResult public mutating func setShared(_ isShared: Bool, for trait: ProfileTrait) -> Bool {
        update(trait) { $0.isShared = isShared }
    }

    /// Records what the person says about `trait` in place of the value from their photos; nil takes their word back.
    /// False, with nothing changed, when the review has no such trait or the statement does not fit it (an option
    /// it does not have, a yes for a choice).
    @discardableResult public mutating func state(_ statement: ProfileStatement?, for trait: ProfileTrait) -> Bool {
        if let statement, statement.value(for: trait) == nil { return false }
        return update(trait) { $0.stated = statement }
    }

    /// The profile the person approved: the shared items only, the person's statements in place of what was
    /// inferred, probabilities rounded. Call it from the person's tap on the button that shares.
    public func approved() -> SharedProfile {
        SharedProfile(catalogVersion: catalogVersion, entries: items.filter(\.isShared).map { item in
            (item.trait, SharedProfile.Entry(item.value, statedByPerson: item.stated != nil, coverage: item.coverage))
        })
    }

    private mutating func update(_ trait: ProfileTrait, _ change: (inout Item) -> Void) -> Bool {
        guard let index = items.firstIndex(where: { $0.trait == trait }) else { return false }
        change(&items[index])
        return true
    }
}

/// What the person says about a trait themselves, on the review screen.
public enum ProfileStatement: Sendable, Hashable {
    /// A `yesNo` trait holds, or does not.
    case yesNo(Bool)
    /// The option of a `oneOf` trait, or the level of a `level` trait, by id.
    case option(String)
    /// None of a `oneOf` trait's options.
    case noneOfTheOptions
    /// The options of an `anyOf` trait that hold, by id; empty for none.
    case options(Set<String>)

    /// The statement as a value of `trait`, or nil when it does not fit the trait.
    func value(for trait: ProfileTrait) -> ProfileValue? {
        let ids = Set(trait.kind.options.map(\.id))
        func choice(_ chosen: String) -> ProfileValue {
            .choice(Dictionary(uniqueKeysWithValues: ids.union([ProfileValue.noneKey]).map { ($0, $0 == chosen ? 1.0 : 0.0) }))
        }
        switch (self, trait.kind) {
        case (.yesNo(let holds), .yesNo): return .probability(holds ? 1 : 0)
        case (.option(let chosen), .oneOf): return ids.contains(chosen) ? choice(chosen) : nil
        case (.noneOfTheOptions, .oneOf): return choice(ProfileValue.noneKey)
        case (.option(let chosen), .level): return ids.contains(chosen) ? .level(chosen) : nil
        case (.options(let chosen), .anyOf):
            return chosen.isSubset(of: ids) ? .selection(Dictionary(uniqueKeysWithValues: chosen.map { ($0, 1.0) })) : nil
        default: return nil
        }
    }
}
