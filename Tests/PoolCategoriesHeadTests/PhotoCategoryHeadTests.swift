import Foundation
@_spi(PoolCLI) import PoolCategories
@_spi(PoolCLI) import PoolCategoriesHead
import Testing

struct PhotoCategoryHeadTests {
    /// Three labels over two dimensions: each row is `[w0, w1, bias]`.
    private func head(_ rows: [[Float]], labels: [String] = ["Food", "Nature", "Other"]) throws -> PhotoCategoryHead {
        let weights = rows.flatMap { $0 }.map { Float16($0) }.withUnsafeBufferPointer { Data(buffer: $0) }
        let json = try JSONSerialization.data(withJSONObject: [
            "revision": 3, "dimension": 2, "labels": labels, "weights": weights.base64EncodedString(),
        ])
        return try PhotoCategoryHead(json: json)
    }

    @Test func picksTheLabelItsRowScoresHighest() throws {
        let label = try #require(try head([[8, 0, 0], [0, 8, 0], [0, 0, 0]]).label([1, 0]))
        #expect(label.category == "Food")
        #expect(label.inPool)
        #expect(label.confidence > 0.99)
    }

    @Test func keepsACloseCallAndOtherOutOfAlbums() throws {
        let close = try #require(try head([[1, 0, 0], [0.9, 0, 0], [0, 0, 0]]).label([1, 0]))
        #expect(close.category == "Food")
        #expect(!close.inPool)
        let other = try #require(try head([[0, 0, 0], [0, 0, 0], [0, 0, 9]]).label([1, 0]))
        #expect(other.category == "Other")
        #expect(!other.inPool)
    }

    @Test func rejectsWeightsThatDoNotMatchTheLabels() {
        #expect(throws: CategoryError.unreadable("The photo category head's weights do not match its labels.")) { try head([[1, 0, 0]]) }
    }

    @Test func aVectorOfAnotherModelGetsNoLabel() throws {
        #expect(try head([[8, 0, 0], [0, 8, 0], [0, 0, 0]]).label([1, 0, 0]) == nil)
    }

    @Test func labelsABatchInOrderUnderItsRevision() throws {
        let head = try head([[8, 0, 0], [0, 8, 0], [0, 0, 0]])
        #expect(head.revision == "photo3")
        #expect(head.labels(for: [[0, 1], [1, 0, 0], [1, 0]]).map { $0?.category } == ["Nature", nil, "Food"])
    }
}
