import Foundation
internal import GRDB
import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
import PoolSearch
@_spi(PoolCLI) import PoolPeopleTesting
@_spi(PoolCLI) import PoolPlacesTesting
import Testing

@Suite struct StopWritingTests {
    @Test func aStopBetweenStatementsRollsTheTransactionBackAndLaterWritesFail() throws {
        let store = try PhotoStore(url: temporaryURL("stop"), signature: "test")
        #expect(throws: IndexError.cancelled) {
            try store.write { db in
                try db.execute(sql: "CREATE TABLE probe (n INTEGER)")
                try db.execute(sql: "INSERT INTO probe VALUES (1)")
                // Stopped after the last statement and before the commit.
                store.stopWriting()
            }
        }
        #expect(try store.read { db in try Bool.fetchOne(db, sql: "SELECT COUNT(*) > 0 FROM sqlite_master WHERE name = 'probe'") } == false)
        #expect(throws: IndexError.cancelled) { try store.markDetailsRead(source: "photos") }
    }

    @Test func aReadOnlyStoreNeitherMakesNorMigratesAnIndex() throws {
        let url = temporaryURL("read-only")
        let open = { () throws(IndexError) in
            try PhotoStore(url: url, signature: "test", people: InMemoryPeopleStore(), countries: FixedPlaceLookup([]), categoryNames: [], creatorSource: "photos", readOnly: true)
        }
        #expect(throws: IndexError.self) { try open() }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        _ = try PhotoStore(url: url, signature: "test")
        let reader = try open()
        #expect(try reader.progress().total == 0)
        #expect(throws: IndexError.self) { try reader.markDetailsRead(source: "photos") }
    }

    @Test func aReadOnlyStoreRefusesAnIndexOneMigrationBehindAndLeavesItThere() throws {
        let url = temporaryURL("behind")
        let migrations = PhotoStore.migrator.migrations
        try PhotoStore.migrator.migrate(DatabaseQueue(path: url.path), upTo: migrations[migrations.count - 2])
        #expect(throws: IndexError.storage("The index waits for a migration that only a pass makes.")) {
            try PhotoStore(url: url, signature: "test", people: InMemoryPeopleStore(), countries: FixedPlaceLookup([]), categoryNames: [], creatorSource: "photos", readOnly: true)
        }
        let applied = try DatabaseQueue(path: url.path).read { try PhotoStore.migrator.appliedIdentifiers($0) }
        #expect(applied.count == migrations.count - 1)
    }
}
