/// What the photos say about the traits an app asked for, before the person has seen it.
///
/// A draft stays on the device: it cannot be encoded, and it names photos. Show it to the person as a
/// `ProfileReview`; what they approve is a `SharedProfile`, the only value meant to leave the app.
public struct ProfileDraft: Sendable, Hashable {
    /// The version of the catalog the answers come from.
    public let catalogVersion: String
    /// One entry per trait asked for, in the order asked.
    public let entries: [Entry]

    /// One trait's answer with the photos a review screen may show beside it.
    public struct Entry: Sendable, Hashable, Identifiable {
        /// The trait answered.
        public let trait: ProfileTrait
        /// What the photos say, in a shape the trait can hold.
        public let answer: ProfileAnswer
        /// Ids of a few of the person's photos behind the answer, from different days, best first: for thumbnails
        /// on the review screen. Empty for an unknown.
        public let examples: [String]

        /// The trait's id.
        public var id: String { trait.id }

        /// An entry for a preview or a test; `answer` is brought into a shape `trait` can hold.
        public init(trait: ProfileTrait, answer: ProfileAnswer, examples: [String] = []) {
            self.trait = trait
            self.answer = answer.fitted(to: trait)
            self.examples = examples
        }
    }

    /// A draft for a preview or a test: `PhotoIndex.profile(_:)` makes the one read from the person's photos.
    /// A trait given twice keeps its first entry.
    public init(entries: [Entry]) {
        catalogVersion = ProfileCatalog.current.version
        var seen = Set<String>()
        self.entries = entries.filter { seen.insert($0.trait.id).inserted }
    }
}
