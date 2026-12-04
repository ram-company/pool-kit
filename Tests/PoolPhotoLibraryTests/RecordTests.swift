import CoreLocation
import Foundation
import Photos
@testable import PoolPhotoLibrary
import PoolSources
import Testing

/// An app's record for a photo is the one the listing gives, so pictures it loads are keyed as the index keys them.
struct RecordTests {
    final class EditedLivePhoto: PHAsset, @unchecked Sendable {
        static let taken = Date(timeIntervalSince1970: 1_700_000_000)
        static let edited = Date(timeIntervalSince1970: 1_700_000_500)

        override var localIdentifier: String { "A1B2/L0/001" }
        override var mediaType: PHAssetMediaType { .image }
        override var mediaSubtypes: PHAssetMediaSubtype { [.photoLive, .photoHDR] }
        override var pixelWidth: Int { 4032 }
        override var pixelHeight: Int { 3024 }
        override var creationDate: Date? { Self.taken }
        override var modificationDate: Date? { Self.edited }
        override var location: CLLocation? { CLLocation(latitude: 13.75, longitude: 100.5) }
        override var isFavorite: Bool { true }
        override var duration: TimeInterval { 0 }
        override var burstIdentifier: String? { nil }
        override var adjustmentsState: PHAsset.AdjustmentsState { .userAdjusted }
        override var adjustmentTimestamp: Date? { Self.edited }
    }

    @Test func theCallGivesTheRecordTheListingGives() {
        let asset = EditedLivePhoto()
        let stale = StoredDetails(modificationDate: EditedLivePhoto.taken, caption: "old", keywords: [], rating: nil)

        let record = PhotoLibrarySource.record(for: asset)

        #expect(record == PhotoRecord(asset, stored: nil))
        #expect(record == PhotoRecord(asset, stored: stale))
        #expect(record.id == "A1B2/L0/001")
        #expect(record.source == PhotoLibrarySource.sourceID)
        #expect(record.contentSignature == "4032x3024@1700000500")
        #expect(record.kind == .live)
        #expect(record.traits.isSuperset(of: [.live, .hdr, .edited]))
        #expect(record.location == Coordinate(latitude: 13.75, longitude: 100.5))
    }
}
