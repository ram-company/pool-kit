/// A source that knows how many photos a whole listing names before it lists them, and counts them as it goes,
/// so a pass can show how far the listing is.
package protocol CountedListing: AssetSource {
    /// How many photos a whole listing would name now, read at once; 0 without access.
    func listingCount() async -> Int

    /// `assets(reusing:)`, calling `listed` with the photos named so far, often enough to move a bar.
    func assets(reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void) async throws(SourceError) -> [PhotoRecord]
}
