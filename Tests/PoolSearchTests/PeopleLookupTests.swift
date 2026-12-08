@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolSearchTesting
import Testing

@Suite struct PeopleLookupTests {
    private let lookup = FixedPeopleLookup([
        "anna": PersonPhotos(person: PersonRef(id: "p1", name: "Anna"), photoRows: [1, 2], faces: [10, 11]),
        "max": PersonPhotos(person: PersonRef(id: "p2", name: "Max"), photoRows: [3], faces: [12]),
    ])

    @Test func peopleAreResolvedInNameOrderIntoRowsAndFaces() throws {
        var query = PhotoQuery()
        query.people = ["max", "anna"]
        let resolved = try lookup.resolving(query)
        #expect(resolved.resolution.personRows == [[1, 2], [3]])
        #expect(resolved.resolution.personFaces == [10, 11, 12])
        #expect(resolved.resolution.resolvedFilters == [
            ResolvedFilter(filter: .person, asked: "anna", means: ["Anna"], ids: ["p1"]),
            ResolvedFilter(filter: .person, asked: "max", means: ["Max"], ids: ["p2"]),
        ])
        // Resolving again reports each person once.
        #expect(try lookup.resolving(resolved).resolution.resolvedFilters == resolved.resolution.resolvedFilters)
    }

    @Test func anyOfThePeopleIsOneListOfTheirPhotosTogether() throws {
        var query = PhotoQuery()
        query.people = ["max", "anna"]
        query.peopleMatch = .any
        let resolved = try lookup.resolving(query)
        #expect(resolved.resolution.personRows == [[1, 2, 3]])
        #expect(resolved.resolution.personFaces == [10, 11, 12])
    }

    @Test func aQueryWithoutPeopleIsLeftAsItIsAndAnUnknownNameThrows() throws {
        #expect(try lookup.resolving(PhotoQuery()) == PhotoQuery())
        var query = PhotoQuery()
        query.people = ["anna", "bob"]
        #expect(throws: UnknownPerson(name: "bob")) { try lookup.resolving(query) }
    }
}
