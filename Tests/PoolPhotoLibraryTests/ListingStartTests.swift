import Foundation
import Photos
@testable import PoolPhotoLibrary
@_spi(PoolCLI) import PoolSources
import Testing

/// The photos a pass asks Photos to read ahead of its listing, as a fetch's predicate over the keys a fetch may filter by.
struct ListingStartTests {
    /// What the predicate reads of an asset, by the names PhotoKit gives them.
    private func asset(taken seconds: Double, type: PHAssetMediaType = .image, subtypes: PHAssetMediaSubtype = [], favorite: Bool = false) -> NSDictionary {
        [
            "creationDate": Date(timeIntervalSince1970: seconds) as NSDate, "mediaType": type.rawValue, "mediaSubtypes": subtypes.rawValue,
            "isFavorite": favorite,
        ]
    }

    @Test func datesAreFromTheFirstMomentAndBeforeTheLast() {
        let start = ListingStart(from: Date(timeIntervalSince1970: 100), to: Date(timeIntervalSince1970: 200))
        let predicate = PhotoLibrarySource.predicate(for: start)
        #expect(predicate.evaluate(with: asset(taken: 100)))
        #expect(predicate.evaluate(with: asset(taken: 199)))
        #expect(!predicate.evaluate(with: asset(taken: 99)))
        #expect(!predicate.evaluate(with: asset(taken: 200)))
    }

    @Test func favouritesAndKindsNarrowIt() {
        let favourites = PhotoLibrarySource.predicate(for: ListingStart(favoritesOnly: true))
        #expect(favourites.evaluate(with: asset(taken: 1, favorite: true)))
        #expect(!favourites.evaluate(with: asset(taken: 1)))

        let kinds = PhotoLibrarySource.predicate(for: ListingStart(kinds: [.live, .video]))
        #expect(kinds.evaluate(with: asset(taken: 1, subtypes: .photoLive)))
        #expect(kinds.evaluate(with: asset(taken: 1, type: .video)))
        #expect(!kinds.evaluate(with: asset(taken: 1)))

        let photos = PhotoLibrarySource.predicate(for: ListingStart(kinds: [.photo], excludesScreenshots: true))
        #expect(photos.evaluate(with: asset(taken: 1)))
        #expect(!photos.evaluate(with: asset(taken: 1, subtypes: .photoLive)))
        #expect(!photos.evaluate(with: asset(taken: 1, subtypes: .photoScreenshot)))

        let screens = PhotoLibrarySource.predicate(for: ListingStart(kinds: [.screenshot, .screenRecording]))
        #expect(screens.evaluate(with: asset(taken: 1, subtypes: .photoScreenshot)))
        #expect(screens.evaluate(with: asset(taken: 1, type: .video, subtypes: .videoScreenRecording)))
        #expect(!screens.evaluate(with: asset(taken: 1, type: .video)))
    }

    @Test func aStartThatNamesEveryPhotoIsNoStart() {
        #expect(ListingStart().isEmpty)
        #expect(!ListingStart(favoritesOnly: true).isEmpty)
    }
}
