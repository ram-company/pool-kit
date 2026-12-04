import Foundation
@testable import PoolPhotoLibrary
import PoolSources
import PoolSourcesTesting
import Synchronization
import Testing

/// The source's own reads refuse a library that is not available: none of them reads it as empty.
/// Each library here is unavailable from the first look, so a guarded read never reaches Photos.
struct LibraryProbeTests {
    final class Looks: Sendable {
        let count = Mutex(0)
    }

    static func source(access: PhotoLibrarySource.Access = .authorized, available: Bool, looks: Looks = Looks()) -> PhotoLibrarySource {
        PhotoLibrarySource(
            fetchesFromICloud: false, internals: nil, images: FixedImageLoader(),
            library: .init(access: { access }, isAvailable: { looks.count.withLock { $0 += 1 }; return available }),
        )
    }

    @Test func theListingOfAnUnavailableLibraryIsRefused() async {
        let looks = Looks()
        await #expect(throws: PhotoLibrarySource.unavailable) { try await Self.source(available: false, looks: looks).assets(reusing: [:]) }
        #expect(looks.count.withLock { $0 } == 1)
    }

    @Test func theAlbumsOfAnUnavailableLibraryAreRefused() async {
        await #expect(throws: PhotoLibrarySource.unavailable) { try await Self.source(available: false).albums() }
    }

    /// Asked before the saved position is read, so even a position it cannot read is refused, not answered with nil.
    @Test func theHistoryOfAnUnavailableLibraryIsRefused() async {
        let position = PhotoLibrarySource.position(archived: Data("token".utf8), fields: .current)
        await #expect(throws: PhotoLibrarySource.unavailable) { try await Self.source(available: false).changes(since: position) }
    }

    @Test func anUnavailableLibraryWithholdsWhatItShares() async {
        #expect(await Self.source(available: false).readable() == .withheld(PhotoLibrarySource.unavailable))
        #expect(await Self.source(access: .limited, available: false).readable() == .withheld(PhotoLibrarySource.unavailable))
    }

    /// A grant read before any change is at revision zero, so a library without access must not read as zero too.
    @Test(arguments: [PhotoLibrarySource.Access.denied, .restricted, .notDetermined])
    func aLibraryWithoutAccessIsAtNoRevisionAGrantCanHave(access: PhotoLibrarySource.Access) {
        #expect(Self.source(access: access, available: true).changeRevision < 0)
    }

    @Test func withoutAccessNothingIsAskedOfTheLibrary() async throws {
        let looks = Looks()
        let source = Self.source(access: .denied, available: false, looks: looks)
        await #expect(throws: SourceError.access(.denied)) { try await source.assets(reusing: [:]) }
        #expect(try await source.changes(since: Data([1])) == nil)
        #expect(await source.changePosition() == nil)
        #expect(looks.count.withLock { $0 } == 0)
    }
}
