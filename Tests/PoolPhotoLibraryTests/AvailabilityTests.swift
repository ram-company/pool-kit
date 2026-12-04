@testable import PoolPhotoLibrary
import PoolSources
import Testing

/// A listing taken while the library is unavailable is refused, never read as an empty library.
@Suite struct AvailabilityTests {
    typealias Source = PhotoLibrarySource

    @Test func aLibraryThatTurnsUnavailableDuringTheListingIsNotAnEmptyLibrary() {
        var available = true
        let listing = Source.whileAvailable({ available }) { () -> [String] in
            available = false
            return []
        }
        #expect(listing == .failure(Source.unavailable))
    }

    @Test func anUnavailableLibraryIsNotRead() {
        var reads = 0
        let listing = Source.whileAvailable({ false }) { reads += 1 }
        #expect(reads == 0)
        #expect(throws: Source.unavailable) { try listing.get() }
    }

    @Test func anAvailableLibraryGivesItsListing() {
        #expect(Source.whileAvailable({ true }) { ["a", "b"] } == .success(["a", "b"]))
    }
}
