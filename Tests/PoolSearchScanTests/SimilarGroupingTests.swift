import Foundation
import PoolSearch
@_spi(PoolCLI) import PoolSearchScan
import PoolSources
import Testing

@Suite struct SimilarGroupingTests {
    private func photo(_ id: String, at seconds: Double) -> PhotoRecord {
        let date = Date(timeIntervalSince1970: seconds)
        return PhotoRecord(
            id: id, source: "a", contentSignature: "1", creationDate: date, modificationDate: date, location: nil,
            kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 10, pixelHeight: 10, duration: .zero,
        )
    }

    /// A unit vector `degrees` round from the first axis.
    private func turned(_ degrees: Double) -> [Float] {
        let radians = degrees * .pi / 180
        return [Float(cos(radians)), Float(sin(radians))]
    }

    private func grouped(_ photos: [(String, Double, [Float])], minimumSimilarity: Double = 0.98, window: Duration = .seconds(25)) -> [[String]] {
        var grouping = SimilarGrouping(minimumSimilarity: minimumSimilarity, window: window)
        for (id, seconds, vector) in photos {
            vector.map(Float16.init).withUnsafeBufferPointer { grouping.add(photo(id, at: seconds), vector: $0) }
        }
        return grouping.finish().map { $0.photos.map(\.id) }
    }

    @Test func retakesGroupAndAPhotoUnlikeThemStaysOut() {
        let groups = grouped([("a", 0, turned(0)), ("b", 5, turned(1)), ("c", 8, turned(90)), ("d", 12, turned(2))])
        #expect(groups == [["a", "b", "d"]])
    }

    @Test func aSeriesThatDriftsSplitsAtTheWindowFromTheGroupsFirstPhoto() {
        // Each step is 10 degrees (0.985 alike), so neighbours join, but 30 s is past the first photo's window.
        let groups = grouped((0..<5).map { n in ("p\(n)", Double(n) * 10, turned(Double(n) * 10)) })
        #expect(groups == [["p0", "p1", "p2"], ["p3", "p4"]])
    }

    @Test func aPhotoJoinsTheOpenGroupItIsMostAlikeTo() {
        let groups = grouped([("a", 0, turned(0)), ("b", 1, turned(30)), ("c", 2, turned(16)), ("d", 3, turned(1))], minimumSimilarity: 0.9)
        // c is 0.961 alike to a and 0.970 to b: enough for either group, and b's is the closer.
        #expect(groups == [["a", "d"], ["b", "c"]])
    }

    @Test func groupsComeInTheOrderTheyStartAndSinglesAreLeftOut() {
        let groups = grouped([("a", 0, turned(0)), ("b", 1, turned(45)), ("c", 2, turned(46)), ("d", 3, turned(1)), ("e", 100, turned(0))])
        #expect(groups == [["a", "d"], ["b", "c"]])
    }
}
