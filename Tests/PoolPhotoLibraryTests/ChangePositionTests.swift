import Foundation
@testable import PoolPhotoLibrary
import Testing

/// A saved position says which of a photo's fields its listing read.
struct ChangePositionTests {
    typealias Fields = PhotoLibrarySource.ListingFields
    let token = Data("archived token".utf8)

    @Test func aPositionGivesBackItsTokenToAListingThatReadsAlike() {
        for fields in Fields.allCases {
            #expect(PhotoLibrarySource.archived(from: PhotoLibrarySource.position(archived: token, fields: fields), fields: fields) == token)
        }
    }

    /// A system that gives more of a photo's fields must read them for every photo once, which only a whole listing does.
    @Test func aPositionFromAListingThatReadOtherFieldsIsRefused() {
        for saved in Fields.allCases {
            for now in Fields.allCases where now != saved {
                #expect(PhotoLibrarySource.archived(from: PhotoLibrarySource.position(archived: token, fields: saved), fields: now) == nil, "\(saved) read under \(now)")
            }
        }
    }

    @Test func eachSystemReadsTheFieldsItGives() {
        #expect(Fields.allCases == [.beforeOS26, .typeAndAddedDate, .captionsAndRatings])
        let expected: Fields = if #available(macOS 27, iOS 27, visionOS 27, *) { .captionsAndRatings }
            else if #available(macOS 26, iOS 26, visionOS 26, *) { .typeAndAddedDate } else { .beforeOS26 }
        #expect(Fields.current == expected)
    }

    @Test func aPositionWithNoTokenOrAnUnknownFormatIsRefused() {
        #expect(PhotoLibrarySource.archived(from: Data(), fields: .beforeOS26) == nil)
        #expect(PhotoLibrarySource.archived(from: Data([1]), fields: .beforeOS26) == nil)
        #expect(PhotoLibrarySource.archived(from: Data([9]) + token, fields: .beforeOS26) == nil)
    }
}
