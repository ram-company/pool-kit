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
        public let trait: ProfileTrait
        public let answer: ProfileAnswer
        /// Ids of a few of the person's photos behind the answer, from different days, best first: for thumbnails
        /// on the review screen. Empty for an unknown.
        public let examples: [String]

        public var id: String { trait.id }

        package init(trait: ProfileTrait, answer: ProfileAnswer, examples: [String]) {
            self.trait = trait
            self.answer = answer
            self.examples = examples
        }
    }

    package init(catalogVersion: String, entries: [Entry]) {
        self.catalogVersion = catalogVersion
        self.entries = entries
    }
}
