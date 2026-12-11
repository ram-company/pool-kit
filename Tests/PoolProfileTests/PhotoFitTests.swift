import Foundation
@testable import PoolProfile
import Testing

struct PhotoFitTests {
    private let draft = PhotoFit(entries: [
        .init(id: "boots", fit: 0.82), .init(id: "golf", fit: 0.1), .init(id: "tent", fit: 0.82), .init(id: "wine", fit: 0.5),
        .init(id: "boots", fit: 0.1), .init(id: "odd", fit: .nan), .init(id: "sure", fit: 7),
    ])

    @Test func itemsComeBackBestFirstOnceEachAndWithinZeroToOne() {
        #expect(draft.entries.map(\.id) == ["sure", "boots", "tent", "wine", "odd", "golf"])
        #expect(draft.entries.map(\.fit) == [1, 0.82, 0.82, 0.5, 0.5, 0.1])
        #expect(draft.entries.map(\.level) == [.likely, .likely, .likely, .unsure, .unsure, .unlikely])
        #expect(draft.likely == ["sure", "boots", "tent"])
    }

    @Test func aDraftThatCouldSayNothingKeepsTheOrderGivenAndIsUnsure() {
        let draft = PhotoFit(entries: [.init(id: "b", fit: 0.9), .init(id: "a", fit: 0.1)], unknown: .tooFewPhotos)
        #expect(draft.entries.map(\.id) == ["b", "a"])
        #expect(draft.entries.allSatisfy { $0.level == .unsure })
        #expect(draft.likely.isEmpty)
        #expect(draft.coverage == 1)
        #expect(PhotoFit(entries: [], unknown: .stillIndexing, coverage: 0.3).coverage == 0.3)
        #expect(PhotoFit(entries: [], coverage: -2).coverage == 0)
    }

    @Test func onlyWhatThePersonApprovesCanBeSentAndItIsRounded() throws {
        #expect(!((draft as Any) is any Encodable))
        var review = FitReview(draft)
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
}
