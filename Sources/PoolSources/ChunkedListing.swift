public import Foundation

/// A source that hands a whole listing over as it reads it, newest first, so a pass can start on the first photos
/// while the rest are still being listed.
package protocol ChunkedListing: CountedListing {
    /// `assets(reusing:listed:)`, read newest first, with each run of photos handed to `chunk` as it is read. With
    /// `start`, the photos it names are read and handed over ahead of the listing, newest first and no more than
    /// `ListingStart.limit` of them; they come again at their place in it. The value returned is the listing alone.
    func assets(
        reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void, startingWith start: ListingStart?,
        chunk: @escaping @Sendable (ListingChunk) -> Void,
    ) async throws(SourceError) -> [PhotoRecord]
}

/// A run of photos a listing has read.
package struct ListingChunk: Sendable {
    package var records: [PhotoRecord]
    /// Read ahead of the listing for a `ListingStart`: they say nothing about how far the listing itself has got.
    package var isAhead: Bool

    package init(records: [PhotoRecord], isAhead: Bool) {
        self.records = records
        self.isAhead = isAhead
    }
}

/// The photos a pass wants first, by what a source can find without reading every photo: dates, favourites and kinds.
package struct ListingStart: Sendable, Hashable {
    /// Taken on or after this.
    package var from: Date?
    /// Taken before this.
    package var to: Date?
    package var favoritesOnly = false
    /// Any of these; empty for every kind.
    package var kinds: Set<PhotoKind> = []
    package var excludesScreenshots = false

    /// The most photos a source reads ahead: they are read again in the listing, so more would cost the listing itself.
    package static let limit = 4_096

    package init(from: Date? = nil, to: Date? = nil, favoritesOnly: Bool = false, kinds: Set<PhotoKind> = [], excludesScreenshots: Bool = false) {
        self.from = from
        self.to = to
        self.favoritesOnly = favoritesOnly
        self.kinds = kinds
        self.excludesScreenshots = excludesScreenshots
    }

    /// Whether it narrows anything: a start that names every photo is the listing's own order.
    package var isEmpty: Bool { self == ListingStart() }
}
