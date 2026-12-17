import Foundation
@testable import PoolProfile
import Testing

struct PhotoFitTests {
    private let fits = PhotoFit(entries: [
        .init(id: "boots", fit: 0.82), .init(id: "golf", fit: 0.1), .init(id: "tent", fit: 0.82), .init(id: "wine", fit: 0.5),
        .init(id: "boots", fit: 0.1), .init(id: "odd", fit: .nan), .init(id: "sure", fit: 7),
    ])

    @Test func itemsComeBackBestFirstOnceEachAndWithinZeroToOne() {
        #expect(fits.entries.map(\.id) == ["sure", "boots", "tent", "wine", "odd", "golf"])
        #expect(fits.entries.map(\.fit) == [1, 0.82, 0.82, 0.5, 0.5, 0.1])
        #expect(fits.entries.map(\.level) == [.likely, .likely, .likely, .unsure, .unsure, .unlikely])
        #expect(fits.likely == ["sure", "boots", "tent"])
    }

    @Test func fitsThatCouldSayNothingKeepTheOrderGivenAndAreUnsure() {
        let fits = PhotoFit(entries: [.init(id: "b", fit: 0.9), .init(id: "a", fit: 0.1)], unknown: .tooFewPhotos)
        #expect(fits.entries.map(\.id) == ["b", "a"])
        #expect(fits.entries.allSatisfy { $0.level == .unsure })
        #expect(fits.likely.isEmpty)
        #expect(fits.coverage == 1)
        #expect(PhotoFit(entries: [], unknown: .stillIndexing, coverage: 0.3).coverage == 0.3)
        #expect(PhotoFit(entries: [], coverage: -2).coverage == 0)
    }

    @Test func onlyWhatThePersonApprovesCanBeSentAndItIsRounded() throws {
        #expect(!((fits as Any) is any Encodable))
        var review = FitReview(fits)
        let left = review.setShared(false, for: "wine")
        let missing = review.setShared(false, for: "nothing")
        #expect(left && !missing)
        let shared = review.approved()
        #expect(shared.items.map(\.id) == ["sure", "boots", "tent", "odd", "golf"])
        #expect(shared.items.map(\.fit) == [0.95, 0.8, 0.8, 0.5, 0.1])
        #expect(shared.items.map(\.level) == [.likely, .likely, .likely, .unsure, .unlikely])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(shared), as: UTF8.self)
        #expect(json.hasPrefix(#"{"approvedByPerson":true,"items":[{"fit":0.95,"id":"sure","level":"likely"}"#))
        #expect(try JSONDecoder().decode(SharedFit.self, from: Data(json.utf8)) == shared)
    }

    @Test(arguments: [
        #"{"approvedByPerson":false,"items":[]}"#, #"{"items":[]}"#, #"{"approvedByPerson":true,"items":[{"id":"a","fit":1.5,"level":"likely"}]}"#,
    ])
    func malformedSharedFitsAreRefused(json: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SharedFit.self, from: Data(json.utf8)) }
    }

    @Test func aDecodedItemsWordIsItsFits() throws {
        let shared = try JSONDecoder().decode(SharedFit.self, from: Data(#"{"approvedByPerson":true,"items":[{"id":"a","fit":0.1,"level":"likely"}]}"#.utf8))
        #expect(shared.items[0].level == .unlikely)
    }

    /// The word a review shows is the word that is shared: 0.74 leaves as 0.75, which is likely.
    @Test(arguments: [0.74, 0.26, 0.5]) func aReviewItemsLevelIsTheSharedOne(fit: Double) throws {
        let review = FitReview(PhotoFit(entries: [.init(id: "a", fit: fit)]))
        let item = try #require(review.items.first)
        #expect(item.level == review.approved().items.first?.level)
    }
}
