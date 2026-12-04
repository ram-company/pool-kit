import CoreMedia
import Foundation
@_spi(PoolCLI) import PoolSearch
import PoolSources
import Testing

/// Saved queries and the `pool` documents hold these values: a video's length and position stay a number of seconds.
@Suite struct VideoTimeCodingTests {
    private func document(_ value: some Encodable) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private func roundTrip<Value: Codable>(_ value: Value) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
    }

    private let video = PhotoRecord(
        id: "v", source: "a", contentSignature: "1", creationDate: nil, modificationDate: nil, location: nil, kind: .video,
        isScreenshot: false, isFavorite: false, pixelWidth: 10, pixelHeight: 10, duration: .milliseconds(12_500))

    @Test func aRecordKeepsItsLengthAsSeconds() throws {
        #expect(try document(video)["duration"] as? Double == 12.5)
        #expect(try roundTrip(video) == video)
    }

    @Test func aSavedQueryKeepsItsLengthsAsSeconds() throws {
        var query = PhotoQuery()
        query.minimumDuration = .seconds(3)
        query.maximumDuration = .milliseconds(90_250)
        let json = try document(query)
        #expect(json["minimumDuration"] as? Double == 3 && json["maximumDuration"] as? Double == 90.25)
        #expect(try roundTrip(query) == query)
        #expect(try document(PhotoQuery())["minimumDuration"] == nil)
    }

    @Test func aMatchAndAnAreaHitKeepTheirMomentAsSeconds() throws {
        let match = Match(photo: video, score: 0.3, area: nil, moment: .milliseconds(4_500))
        #expect(try document(match)["moment"] as? Double == 4.5)
        #expect(try roundTrip(match) == match)
        let hit = AreaHit(
            id: "v", kind: "video", date: nil, score: 0.3, moment: .milliseconds(2_500), meters: 0, verified: nil, latitude: 0, longitude: 0)
        #expect(try document(hit)["moment"] as? Double == 2.5)
        #expect(try roundTrip(hit) == hit)
        #expect(try document(Match(photo: video, score: nil, area: nil))["moment"] == nil)
    }

    @Test func aShortestLengthAboveTheLongestIsRefused() {
        var query = PhotoQuery()
        query.minimumDuration = .seconds(10)
        query.maximumDuration = .milliseconds(9_999)
        #expect(throws: QueryError.conflict(.durationsCrossed)) { try query.requireNoConflicts() }
        query.maximumDuration = .seconds(10)
        #expect(throws: Never.self) { try query.requireNoConflicts() }
    }

    @Test(arguments: [1e30, -1, 1e300])
    func aSavedLengthNoVideoCanHaveIsRefusedWhenRead(seconds: Double) throws {
        var json = try document(PhotoQuery())
        json["minimumDuration"] = seconds
        let data = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(PhotoQuery.self, from: data) }
    }

    @Test func aMediaTimeThatIsNotANumberHasNoLength() {
        for time in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity] { #expect(Duration(time) == nil) }
        #expect(Duration(CMTime(value: 30, timescale: 10)) == .seconds(3))
        for seconds in [Double.nan, .infinity, -.infinity, -1, 1e30] { #expect(Duration(seconds: seconds) == nil) }
        #expect(Duration(seconds: 12.5) == .milliseconds(12_500))
    }
}
