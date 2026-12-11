package import CoreGraphics
import Foundation
package import PoolSources
package import Synchronization

/// A source that hands its listing over in runs, newest first, as a library's first listing does, and can be held or
/// failed between two runs: for tests of what an index holds while a listing is still open.
package struct RunsSource: ChunkedListing {
    package final class Log: Sendable {
        /// The photos whose image was asked for, in order.
        package let loaded = Mutex<[String]>([])
        /// What each listing was asked to read ahead.
        package let starts = Mutex<[ListingStart?]>([])
        /// Images by photo id; a test may change them while a pass runs.
        package let images: Mutex<[String: CGImage]>

        package init(images: [String: CGImage]) {
            self.images = Mutex(images)
        }
    }

    package let id: String
    /// Newest first.
    package var records: [PhotoRecord]
    package var run: Int
    package let log: Log
    /// Asked before each run but the first, with the photos handed over so far; an error ends the listing there.
    package var between: @Sendable (_ handed: Int) async -> SourceError? = { _ in nil }
    /// Told after each run is handed over.
    package var after: @Sendable (_ handed: Int) -> Void = { _ in }

    package init(id: String = "memory", records: [PhotoRecord], run: Int = 2, images: [String: CGImage]) {
        self.id = id
        self.records = records
        self.run = run
        log = Log(images: images)
    }

    package func requireAccess() throws(SourceError) { }
    package func assets() async throws(SourceError) -> [PhotoRecord] { records }
    package func listingCount() async -> Int { records.count }
    package func assets(reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void) async throws(SourceError) -> [PhotoRecord] { records }

    package func assets(
        reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void, startingWith start: ListingStart?,
        chunk: @escaping @Sendable (ListingChunk) -> Void,
    ) async throws(SourceError) -> [PhotoRecord] {
        log.starts.withLock { $0.append(start) }
        if let start {
            let ahead = records.filter { record in
                guard let date = record.creationDate else { return false }
                return start.from.map { date >= $0 } ?? true && start.to.map { date < $0 } ?? true
            }
            chunk(ListingChunk(records: ahead, isAhead: true))
        }
        var handed = 0
        while handed < records.count {
            if handed > 0, let failure = await between(handed) { throw failure }
            let next = Array(records[handed..<min(handed + run, records.count)])
            chunk(ListingChunk(records: next, isAhead: false))
            handed += next.count
            listed(handed)
            after(handed)
        }
        return records
    }

    package func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        log.loaded.withLock { $0.append(asset.id) }
        guard let image = log.images.withLock({ $0[asset.id] }) else { throw .missing }
        return image
    }
}
