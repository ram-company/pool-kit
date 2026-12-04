import GRDB
@_spi(PoolCLI) @testable import PoolIndexSQLite
import PoolSearch
import Testing

@Suite struct FilterTests {
    /// Who a name means is settled before the query runs: rows for some of its people are not enough.
    @Test func aQueryThatNamesPeopleWithoutTheirRowsMatchesNobody() {
        var query = PhotoQuery()
        query.people = ["Anna"]
        #expect(PhotoStore.filters(for: query).clauses.contains("0"))
        query.resolution.personRows = []
        #expect(PhotoStore.filters(for: query).clauses.contains("0"))
        query.resolution.personRows = [[1, 2]]
        #expect(!PhotoStore.filters(for: query).clauses.contains("0"))
    }

    /// The index keeps a video's length as seconds: a query's lengths are compared as seconds.
    @Test func lengthFiltersCompareSeconds() {
        var query = PhotoQuery()
        query.minimumDuration = .milliseconds(2_500)
        query.maximumDuration = .seconds(60)
        let filters = PhotoStore.filters(for: query)
        #expect(filters.clauses.contains("photo.duration >= ?") && filters.clauses.contains("photo.duration <= ?"))
        #expect(filters.arguments.description.contains("2.5") && filters.arguments.description.contains("60.0"))
    }
}
