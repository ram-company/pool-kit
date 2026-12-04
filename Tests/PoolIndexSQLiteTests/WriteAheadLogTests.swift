import Foundation
internal import GRDB
@_spi(PoolCLI) @testable import PoolIndexSQLite
import Testing

@Suite struct WriteAheadLogTests {
    @Test func commitsPastFourMegabytesStayInTheLogInsteadOfBeingCopiedBackEachTime() throws {
        let url = temporaryURL("wal")
        let store = try PhotoStore(url: url, signature: "test")
        try store.write { db in try db.execute(sql: "CREATE TABLE probe (bytes BLOB)") }
        // 20 commits of 1 MB: about 5,000 pages, five times what SQLite copies back at by default.
        for _ in 0 ..< 20 {
            try store.write { db in try db.execute(sql: "INSERT INTO probe VALUES (zeroblob(1048576))") }
        }
        let log = try FileManager.default.attributesOfItem(atPath: url.path + "-wal")[.size] as? Int ?? 0
        #expect(log > 16 * 1_048_576)
    }

    @Test func reclaimingTheLogAfterAPassLeavesNothingBehindWhileTheStoreStaysOpen() throws {
        let url = temporaryURL("wal-reclaim")
        let store = try PhotoStore(url: url, signature: "test")
        try store.write { db in try db.execute(sql: "CREATE TABLE probe (bytes BLOB)") }
        for _ in 0 ..< 20 {
            try store.write { db in try db.execute(sql: "INSERT INTO probe VALUES (zeroblob(1048576))") }
        }
        store.reclaimLog()
        #expect(try FileManager.default.attributesOfItem(atPath: url.path + "-wal")[.size] as? Int == 0)
        #expect(try store.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM probe") } == 20)
    }

    @Test func reclaimingTheLogWaitsForNoReader() throws {
        let url = temporaryURL("wal-reader")
        let store = try PhotoStore(url: url, signature: "test")
        try store.write { db in try db.execute(sql: "CREATE TABLE probe (bytes BLOB)") }
        try store.write { db in try db.execute(sql: "INSERT INTO probe VALUES (zeroblob(1048576))") }
        // Another process's search, holding the log back mid-read.
        var held = Configuration()
        held.allowsUnsafeTransactions = true
        let reader = try DatabaseQueue(path: url.path, configuration: held)
        try reader.inDatabase { db in
            try db.beginTransaction(.deferred)
            _ = try Int.fetchOne(db, sql: "SELECT count(*) FROM probe")
        }
        try store.write { db in try db.execute(sql: "INSERT INTO probe VALUES (zeroblob(1048576))") }
        let started = ContinuousClock.now
        store.reclaimLog()
        #expect(ContinuousClock.now - started < .seconds(1))
        try reader.inDatabase { db in try db.commit() }
        #expect(try store.write { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM probe") } == 2)
    }

    @Test func theWriterSyncsAtTheNormalLevel() throws {
        let store = try PhotoStore(url: temporaryURL("wal-sync"), signature: "test")
        #expect(try store.write { db in try Int.fetchOne(db, sql: "PRAGMA synchronous") } == 1)
    }
}
