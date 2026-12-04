import Foundation
@testable import PoolPhotoLibrary
import PoolSources
import Synchronization
import Testing

/// A listing whose caller is cancelled stops reading and gives no list.
// One test at a time: each stand-in here blocks a thread of Swift's cooperative pool, and a machine with few cores has few.
@Suite(.serialized) struct ListingStopTests {
    static let steps = 2_000

    final class Progress: Sendable {
        let read = Atomic(0)
        let started = AsyncStream<Void>.makeStream()
    }

    /// Reads one item a millisecond, checking the flag before each, as a listing checks it before each photo.
    static func slowListing(_ progress: Progress) -> @Sendable (PhotoLibrarySource.ListingStop) -> Result<Int, SourceError> {
        { stop in
            progress.started.continuation.yield()
            for _ in 0..<steps {
                if stop.isSet { break }
                progress.read.add(1, ordering: .relaxed)
                Thread.sleep(forTimeInterval: 0.001)
            }
            return .success(progress.read.load(ordering: .relaxed))
        }
    }

    @Test func aCancelledListingStopsReadingAndGivesNoList() async {
        let progress = Progress()
        let listing = Task { await PhotoLibrarySource.listing(Self.slowListing(progress)) }
        for await _ in progress.started.stream { break }
        listing.cancel()
        #expect(await listing.value == .failure(PhotoLibrarySource.stopped))
        #expect(progress.read.load(ordering: .relaxed) < Self.steps / 2)
    }

    @Test func aListingNobodyCancelsGivesItsList() async {
        #expect(await PhotoLibrarySource.listing(Self.slowListing(Progress())) == .success(Self.steps))
    }

    @Test func theFlagEndsAnEnumeration() {
        let stop = PhotoLibrarySource.ListingStop()
        var halt: ObjCBool = false
        #expect(!stop.ends(&halt) && !halt.boolValue)
        stop.set()
        #expect(stop.ends(&halt) && halt.boolValue)
    }
}
