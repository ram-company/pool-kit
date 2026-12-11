/// A draft while the person looks at it: every answer shown, each one theirs to correct or leave out.
///
/// Make it from a draft, bind a screen to `items`, and call `approved()` when the person taps the button that
/// shares. `approved()` is the only thing that makes a `SharedProfile` from the person's photos, so calling it
/// without having shown the answers tells the receiver the person agreed to something they never saw.
public struct ProfileReview: Sendable, Hashable {
    /// The version of the catalog the answers come from.
    public let catalogVersion: String
    /// One item per trait of the draft, in its order.
    public private(set) var items: [Item]

    /// One trait as the person sees it.
    public struct Item: Sendable, Hashable, Identifiable {
        /// The trait answered.
        public let trait: ProfileTrait
        /// What the photos said.
        public let inferred: ProfileAnswer
        /// What the person said instead, when they corrected it.
        public fileprivate(set) var stated: ProfileStatement?
        /// Whether the trait goes into the shared profile. The person turns it off to keep it to themselves.
        public fileprivate(set) var isShared = true
        /// Ids of the person's photos behind the inferred answer, for thumbnails.
        public let examples: [String]

        /// The trait's id.
        public var id: String { trait.id }

        /// The answer as it would be shared: the person's when they stated one, else the inferred one.
        public var answer: ProfileAnswer { stated?.answer(for: trait) ?? inferred }
    }

    /// A review of everything in `draft`, each trait shared and none corrected.
    public init(_ draft: ProfileDraft) {
        catalogVersion = draft.catalogVersion
        items = draft.entries.map { Item(trait: $0.trait, inferred: $0.answer, examples: $0.examples) }
    }

    /// Leaves `trait` out of the shared profile, or puts it back. False when the review has no such trait.
    @discardableResult public mutating func setShared(_ isShared: Bool, for trait: ProfileTrait) -> Bool {
        update(trait) { $0.isShared = isShared }
    }

    /// Records what the person says about `trait` in place of the inferred answer; nil takes their word back.
    /// False, with nothing changed, when the review has no such trait or the statement does not fit it (an option
    /// it does not have, a yes for a choice).
    @discardableResult public mutating func state(_ statement: ProfileStatement?, for trait: ProfileTrait) -> Bool {
        if let statement, statement.answer(for: trait) == nil { return false }
        return update(trait) { $0.stated = statement }
    }

    /// The profile the person approved: the shared items only, the person's statements in place of what was
    /// inferred, probabilities rounded. Call it from the person's tap on the button that shares.
    public func approved() -> SharedProfile {
        SharedProfile(catalogVersion: catalogVersion, answers: Dictionary(uniqueKeysWithValues: items.filter(\.isShared).map { item in
            (item.trait.id, SharedProfile.Answer(item.answer, statedByPerson: item.stated != nil))
        }))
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

    /// The statement as an answer to `trait`, or nil when it does not fit the trait.
    func answer(for trait: ProfileTrait) -> ProfileAnswer? {
        let ids = Set(trait.kind.options.map(\.id))
        func choice(_ chosen: String) -> ProfileAnswer {
            .choice(Dictionary(uniqueKeysWithValues: ids.union([ProfileAnswer.noneKey]).map { ($0, $0 == chosen ? 1.0 : 0.0) }))
        }
        switch (self, trait.kind) {
        case (.yesNo(let holds), .yesNo): return .probability(holds ? 1 : 0)
        case (.option(let chosen), .oneOf): return ids.contains(chosen) ? choice(chosen) : nil
        case (.noneOfTheOptions, .oneOf): return choice(ProfileAnswer.noneKey)
        case (.option(let chosen), .level): return ids.contains(chosen) ? .level(chosen) : nil
        case (.options(let chosen), .anyOf):
            return chosen.isSubset(of: ids) ? .selection(Dictionary(uniqueKeysWithValues: chosen.map { ($0, 1.0) })) : nil
        default: return nil
        }
    }
}
