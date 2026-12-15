public import Foundation

/// What the person's photos say about the traits an app named: read it on the device, at once.
///
/// Nobody is asked anything to make it, and the app may use it as it is: to order a screen, pick a default, skip
/// a step. It stays on the device: it cannot be encoded, and it names photos. Only when any of it is to leave the
/// phone does it go through a `ProfileReview`, where the person sees it and approves a `SharedProfile`.
///
/// It can be read while the library is still being indexed. Each entry says how much of its own time window the
/// index covers so far (`coverage`), and the values firm up as that grows, until the entry `isSettled`.
public struct PhotoProfile: Sendable, Hashable {
    /// The version of the catalog the values come from.
    public let catalogVersion: String
    /// One entry per trait named, in the order named.
    public let entries: [Entry]
    /// What the files say about the library the profile was read from; nil for a profile made by hand.
    public let library: Library?

    /// The entries read from the photo files: dates and countries, no picture looked at.
    public var facts: [Entry] { entries.filter { $0.trait.group == .facts } }
    /// The entries inferred from what the photos show.
    public var inferred: [Entry] { entries.filter { $0.trait.group == .inferred } }

    /// One trait's value with the photos a screen may show beside it.
    public struct Entry: Sendable, Hashable, Identifiable {
        /// The trait.
        public let trait: ProfileTrait
        /// What the photos say, in a shape the trait can hold.
        public let value: ProfileValue
        /// How much of the trait's time window is indexed, 0 to 1. It stays under 1 for good when some of the
        /// window's photos could not be embedded: `isSettled` says when to stop waiting.
        public let coverage: Double
        /// Whether the window is as read as it will get: under indexing it is false and the value may still move.
        public let isSettled: Bool
        /// Ids of a few of the person's photos behind the value, from different days, best first: for thumbnails.
        /// Empty for an unknown.
        public let examples: [String]
        /// What was counted for the trait in the photos read so far, whatever the value says, an unknown too;
        /// for a trait with options, the days that show any of them. Nil for a trait that is not read from what
        /// photos show (`newPet`, `travelsAbroad`) and for an entry made by hand without it.
        public let evidence: Evidence?
        /// The same counts for each of the trait's options, by option id; empty for a trait without options.
        public let optionEvidence: [String: Evidence]

        /// The trait's id.
        public var id: String { trait.id }
        /// The value in a few English words for a card.
        public var label: String { value.label(for: trait) }

        /// An entry for a preview or a test; `value` is brought into a shape `trait` can hold. Without
        /// `isSettled`, an entry is settled when its coverage is 1.
        public init(
            trait: ProfileTrait, value: ProfileValue, coverage: Double = 1, isSettled: Bool? = nil, examples: [String] = [],
            evidence: Evidence? = nil, optionEvidence: [String: Evidence] = [:],
        ) {
            self.trait = trait
            self.value = value.fitted(to: trait)
            self.coverage = coverage.isFinite ? min(max(coverage, 0), 1) : 0
            self.isSettled = isSettled ?? (self.coverage >= 1)
            self.examples = examples
            self.evidence = evidence
            self.optionEvidence = optionEvidence
        }
    }

    /// What was counted behind a value: on how many days the person's photos show the thing, among how many days
    /// with photos, and over what stretch of time. Counts, not a judgement: they only grow as more is indexed.
    public struct Evidence: Sendable, Hashable {
        /// Days whose photos show it, as the trait counts a day.
        public let days: Int
        /// Days with any photo read in the trait's window.
        public let activeDays: Int
        /// Different calendar months those days fall in.
        public let months: Int
        /// The first and the last of those days, at the start of the day; nil when there is none.
        public let first: Date?
        public let last: Date?

        /// Counts for a preview or a test.
        public init(days: Int, activeDays: Int, months: Int, first: Date? = nil, last: Date? = nil) {
            self.days = days
            self.activeDays = activeDays
            self.months = months
            self.first = first
            self.last = last
        }
    }

    /// Counts from the photo files the profile read: the person's own photos and Live Photos of the last three years.
    public struct Library: Sendable, Hashable {
        /// Photos with a vector in the index that were read.
        public let photos: Int
        /// Different days those photos were taken on.
        public let days: Int

        /// Counts for a preview or a test.
        public init(photos: Int, days: Int) {
            self.photos = photos
            self.days = days
        }
    }

    /// A profile for a preview or a test: `PhotoIndex.profile(_:)` makes the one read from the person's photos.
    /// A trait given twice keeps its first entry.
    public init(entries: [Entry], library: Library? = nil) {
        catalogVersion = ProfileCatalog.current.version
        var seen = Set<String>()
        self.entries = entries.filter { seen.insert($0.trait.id).inserted }
        self.library = library
    }
}
