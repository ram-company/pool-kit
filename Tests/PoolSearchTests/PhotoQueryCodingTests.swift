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
}
