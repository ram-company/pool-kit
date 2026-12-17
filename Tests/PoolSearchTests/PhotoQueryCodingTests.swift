import Foundation
import PoolSearch
import PoolSources
import Testing

struct PhotoQueryCodingTests {
    /// A query as a search leaves it: the caller's fields and what settling worked out.
    private func settledQuery() -> PhotoQuery {
        var query = PhotoQuery()
        query.texts = ["a dog"]
        query.places = ["Lisbon"]
        query.people = ["Maya"]
        query.placeCandidates = ["Alfama": [[Area(shape: .circle(center: Coordinate(latitude: 38.71, longitude: -9.13), radius: 500))]]]
        query.resolution.personRows = [[1, 2]]
        query.resolution.personFaces = [7]
        query.resolution.placeAreas = [Area(name: "Alfama", shape: .circle(center: Coordinate(latitude: 38.71, longitude: -9.13), radius: 500))]
        query.resolution.placeNamedIDs = ["a"]
        query.resolution.resolvedPlaces = [ResolvedPlace(asked: "Lisbon", places: ["Lisbon, Portugal"])]
        query.resolution.resolvedFilters = [ResolvedFilter(filter: .place, asked: "Lisbon", means: ["Lisbon, Portugal"])]
        return query
    }

    @Test func theSavedFormHoldsOnlyWhatTheCallerAskedFor() throws {
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(settledQuery())) as? [String: Any])
        let engine = ["personRows", "personFaces", "placeAreas", "placeNamedIDs", "resolvedPlaces", "resolvedFilters", "resolution"]
        #expect(Set(object.keys).isDisjoint(with: engine))
        #expect(object["texts"] as? [String] == ["a dog"] && object["places"] as? [String] == ["Lisbon"])
    }

    @Test func aQueryReadBackKeepsItsOutlinesButNothingResolvedAndOneSavedWithTheOldFieldsStillReads() throws {
        let read = try JSONDecoder().decode(PhotoQuery.self, from: JSONEncoder().encode(settledQuery()))
        #expect(read.texts == ["a dog"] && read.places == ["Lisbon"] && read.people == ["Maya"])
        #expect(read.resolution == QueryResolution() && read.placeCandidates == settledQuery().placeCandidates)

        var old = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(read)) as? [String: Any])
        old["personRows"] = [[1, 2]]
        old["resolvedFilters"] = [["filter": "place", "asked": "Lisbon", "means": ["Lisbon, Portugal"]]]
        let fromOld = try JSONDecoder().decode(PhotoQuery.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(fromOld == read)
    }

    @Test func aQuerySavedBeforeAFieldExistedReadsWithThatFieldsDefault() throws {
        let saved = #"{"texts":["a dog"],"people":["Maya"],"limit":20}"#
        let read = try JSONDecoder().decode(PhotoQuery.self, from: Data(saved.utf8))
        #expect(read.texts == ["a dog"] && read.people == ["Maya"] && read.limit == 20)
        #expect(read.textMatch == .average && read.peopleMatch == .all && read.offset == 0 && read.sort == .relevance)

        var any = read
        any.textMatch = .any
        any.peopleMatch = .any
        #expect(try JSONDecoder().decode(PhotoQuery.self, from: JSONEncoder().encode(any)) == any)
    }

    @Test func aMatchSavedBeforeTextScoresAndReasonsReadsWithThemEmpty() throws {
        let date = Date(timeIntervalSince1970: 1_000)
        let photo = PhotoRecord(
            id: "a", source: "photos", contentSignature: "1", creationDate: date, modificationDate: date, location: nil,
            kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 10, pixelHeight: 10, duration: .zero)
        var saved = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Match(photo: photo, score: 0.2, area: nil))) as? [String: Any])
        saved["textScores"] = nil
        saved["reasons"] = nil
        let read = try JSONDecoder().decode(Match.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(read == Match(photo: photo, score: 0.2, area: nil))
    }
}

@Suite struct PhotoQueryValidationTests {
    /// "No screenshots" is a filter like any other: a query with only it asks for every photo but screenshots.
    @Test func aQueryWhoseOnlyFilterLeavesScreenshotsOutIsAQuestion() throws {
        var query = PhotoQuery()
        query.excludeScreenshots = true
        #expect(try query.validated() == query)
        #expect(throws: QueryError.empty) { try PhotoQuery().validated() }
    }
}
