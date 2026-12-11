/// A draft while the person looks at it: every answer shown, each one theirs to correct or leave out.
///
/// Make it from a draft, bind a screen to `items`, and call `approved()` when the person taps the button that
/// shares. `approved()` is the only way to a `SharedProfile`, so calling it without having shown the answers
/// tells the receiver the person agreed to something they never saw.
public struct ProfileReview: Sendable, Hashable {
    /// The version of the catalog the answers come from.
    public let catalogVersion: String
    /// One item per trait of the draft, in its order.
    public private(set) var items: [Item]

    /// One trait as the person sees it.
    public struct Item: Sendable, Hashable, Identifiable {
        public let trait: ProfileTrait
        /// What the photos said.
        public let inferred: ProfileAnswer
        /// What the person said instead, when they corrected it.
        public fileprivate(set) var stated: ProfileStatement?
        /// Whether the trait goes into the shared profile. The person turns it off to keep it to themselves.
        public fileprivate(set) var isShared = true
        /// Ids of the person's photos behind the inferred answer, for thumbnails.
        public let examples: [String]

        public var id: String { trait.id }

        /// The answer as it would be shared: the person's when they stated one, else the inferred one.
        public var answer: ProfileAnswer { stated?.answer(for: trait) ?? inferred }
    }

    public init(_ draft: ProfileDraft) {
        catalogVersion = draft.catalogVersion
        items = draft.entries.map { Item(trait: $0.trait, inferred: $0.answer, examples: $0.examples) }
    }

    /// Leaves `trait` out of the shared profile, or puts it back.
    public mutating func share(_ trait: ProfileTrait, _ isShared: Bool) {
        update(trait) { $0.isShared = isShared }
    }

    /// Records what the person says about `trait` in place of the inferred answer; nil takes their word back.
    /// A statement that does not fit the trait (an option it does not have, a yes for a choice) changes nothing
    /// and returns false.
    @discardableResult public mutating func state(_ statement: ProfileStatement?, for trait: ProfileTrait) -> Bool {
        if let statement, statement.answer(for: trait) == nil { return false }
        update(trait) { $0.stated = statement }
        return true
    }

    /// The profile the person approved: the shared items only, the person's statements in place of what was
    /// inferred, probabilities rounded. Call it from the person's tap on the button that shares.
    public func approved() -> SharedProfile {
        SharedProfile(catalog: catalogVersion, answers: Dictionary(uniqueKeysWithValues: items.filter(\.isShared).map { item in
            (item.trait.id, SharedProfile.Answer(item.answer, statedByPerson: item.stated != nil))
        }))
    }

    private mutating func update(_ trait: ProfileTrait, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.trait == trait }) else { return }
        change(&items[index])
    }
}

/// What the person says about a trait themselves, on the review screen.
public enum ProfileStatement: Sendable, Hashable {
    /// A `yesNo` trait holds, or does not.
    case yesNo(Bool)
    /// The option of a `oneOf` trait or the level of a `level` trait; nil for none of a `oneOf` trait's options.
    case option(String?)
    /// The options of an `anyOf` trait that hold; empty for none.
    case options(Set<String>)

    /// The statement as an answer to `trait`, or nil when it does not fit the trait.
    func answer(for trait: ProfileTrait) -> ProfileAnswer? {
        let ids = Set(trait.kind.options.map(\.id))
        switch (self, trait.kind) {
        case (.yesNo(let holds), .yesNo):
            return .probability(holds ? 1 : 0)
        case (.option(let chosen), .oneOf):
            guard chosen.map(ids.contains) ?? true else { return nil }
            var choice = Dictionary(uniqueKeysWithValues: ids.map { ($0, 0.0) })
            choice[chosen ?? ProfileAnswer.none] = 1
            if chosen != nil { choice[ProfileAnswer.none] = 0 }
            return .choice(choice)
        case (.option(let chosen?), .level):
            return ids.contains(chosen) ? .level(chosen) : nil
        case (.options(let chosen), .anyOf):
            return chosen.isSubset(of: ids) ? .selection(Dictionary(uniqueKeysWithValues: chosen.map { ($0, 1.0) })) : nil
        default:
            return nil
        }
    }
}
