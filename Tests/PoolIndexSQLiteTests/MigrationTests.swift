import Foundation
import GRDB
import os
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
@_spi(PoolCLI) import PoolSearch
import PoolSources
import SQLite3
import Testing

@Suite struct MigrationTests {
    /// An index written before vectors and failures were kept per model (v10, v13) keeps both.
    @Test func anOldIndexKeepsItsVectorsAndFailuresThroughTheMigrations() throws {
        let url = temporaryURL("migrate")
        try writeOldIndex(at: url)

        let store = try PhotoStore(url: url, signature: "test")
        #expect(try store.vector(for: "embedded") == [1, 0])
        #expect(try store.progress() == IndexProgress(total: 3, embedded: 1, failed: 1, located: 0))
        #expect(try store.pendingEmbeddings(after: nil, limit: 10).map(\.record.id) == ["pending"])
        // An old failure meant no pixels, which no other model gets past either.
        let other = try PhotoStore(url: url, signature: "other")
        #expect(Set(try other.pendingEmbeddings(after: nil, limit: 10).map(\.record.id)) == ["embedded", "pending"])
    }

    /// An index from before faces gains the tables, and every photo in it waits for a face pass.
    @Test func anOldIndexGainsFacesWithNothingReadYet() throws {
        let url = temporaryURL("migrate-faces")
        try writeOldIndex(at: url)
        let store = try PhotoStore(url: url, signature: "test")
        #expect(try store.faceProgress() == PhotoStore.FaceProgress(photosRead: 0, faces: 0, grouped: 0, groups: 0))
        #expect(try store.pendingFaces(PhotoQuery(), source: "apple-faceprint", revision: "1", after: nil, limit: 10).count == 3)
        #expect(try store.faceGroups().isEmpty && store.peopleState().isEmpty && store.namedFaces().isEmpty)
    }

    /// After a downgrade, an index a newer pool migrated is refused and the database file is left unchanged.
    @Test func anIndexANewerPoolMigratedIsRefusedAndLeftUntouched() throws {
        let url = temporaryURL("newer")
        _ = try PhotoStore(url: url, signature: "test")
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { try $0.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99 from a newer pool')") }
        try queue.close()
        let bytes = try Data(contentsOf: url)

        #expect(throws: IndexError.newerIndex) {
            _ = try PhotoStore(url: url, signature: "test")
        }
        #expect(try Data(contentsOf: url) == bytes)
    }

    /// The main file alone, as a backup restores it or a copy to another Mac carries it, still opens.
    @Test func anIndexWhoseWALFilesAreGoneStillOpens() throws {
        let url = temporaryURL("no-companions")
        do {
            let store = try PhotoStore(url: url, signature: "test")
            _ = try store.sync([record("1")], source: "a")
        }
        try dropCompanions(of: url)
        let store = try PhotoStore(url: url, signature: "test")
        #expect(try store.progress().total == 1)
    }

    @Test func aNewerIndexWithoutWALFilesIsStillRefusedAndLeftUntouched() throws {
        let url = temporaryURL("newer-no-companions")
        _ = try PhotoStore(url: url, signature: "test")
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { try $0.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99 from a newer pool')") }
        try queue.close()
        try dropCompanions(of: url)
        let bytes = try Data(contentsOf: url)

        #expect(throws: IndexError.newerIndex) {
            _ = try PhotoStore(url: url, signature: "test")
        }
        #expect(try Data(contentsOf: url) == bytes)
    }

    /// A backup taken while pool was writing carries the main file and its `-wal`, not the `-shm`: a
    /// migration only in the `-wal` still makes the index newer, and nothing is created beside it.
    @Test func aNewerMigrationOnlyInARestoredWALIsRefusedAndLeftUntouched() throws {
        let original = temporaryURL("wal-original"), restored = temporaryURL("wal-restored")
        for folder in [original, restored] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let url = original.appending(path: "index.sqlite"), copy = restored.appending(path: "index.sqlite")
        _ = try PhotoStore(url: url, signature: "test")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA wal_autocheckpoint=0; INSERT INTO grdb_migrations (identifier) VALUES ('v99 from a newer pool');", nil, nil, nil) == SQLITE_OK)
        try FileManager.default.copyItem(at: url, to: copy)
        try FileManager.default.copyItem(at: URL(filePath: url.path + "-wal"), to: URL(filePath: copy.path + "-wal"))
        sqlite3_close(db)
        let files = try FileManager.default.contentsOfDirectory(atPath: restored.path).sorted()
        #expect(files == ["index.sqlite", "index.sqlite-wal"])
        let bytes = try Data(contentsOf: copy)

        #expect(throws: IndexError.newerIndex) {
            _ = try PhotoStore(url: copy, signature: "test")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: restored.path).sorted() == files)
        #expect(try Data(contentsOf: copy) == bytes)
    }

    /// Opening a named pipe for reading waits for a writer, so a link to one must be answered
    /// without opening it, or even listing what uninstall would remove hangs.
    @Test func aNamedPipeIsNotAPoolIndexAndIsNeverOpened() throws {
        let folder = temporaryURL("pipe")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pipe = folder.appending(path: "index.sqlite"), link = folder.appending(path: "link.sqlite")
        #expect(mkfifo(pipe.path, 0o600) == 0)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: pipe)

        let probes = ["the pipe is not an index", "the link is not an index", "the link is refused before it is opened"]
        let answers = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
        let done = DispatchSemaphore(value: 0)
        Thread {
            let pipeAnswer = !PhotoStore.isPoolIndex(at: pipe)
            answers.withLock { $0[probes[0]] = pipeAnswer }
            let linkAnswer = !PhotoStore.isPoolIndex(at: link)
            answers.withLock { $0[probes[1]] = linkAnswer }
            let refused: Bool
            do { _ = try SQLiteFile.recorded(at: link); refused = false } catch { refused = true }
            answers.withLock { $0[probes[2]] = refused }
            done.signal()
        }.start()
        // A regression blocks in open(2), which nothing can interrupt: the deadline fails the test instead of the suite hanging.
        let finished = done.wait(timeout: .now() + 10) == .success
        let seen = answers.withLock { $0 }
        try #require(finished, "blocked checking whether \(probes.first { seen[$0] == nil } ?? "?")")
        for probe in probes { #expect(seen[probe] == true, "\(probe)") }
    }

    /// The read before the index opens and GRDB's own reading of the migration records agree.
    @Test func thePreOpenReadOfMigrationsMatchesGRDBs() throws {
        let url = temporaryURL("migrations-agree")
        _ = try PhotoStore(url: url, signature: "test")
        var configuration = Configuration()
        configuration.readonly = true
        let applied = try DatabaseQueue(path: url.path, configuration: configuration).read { try PhotoStore.migrator.appliedIdentifiers($0) }
        #expect(!applied.isEmpty)
        #expect(Set(try SQLiteFile.recorded(at: url).migrations) == applied)
    }

    /// Writes everything back into the main file, then deletes `-wal` and `-shm` as a clean copy would lack them.
    private func dropCompanions(of url: URL) throws {
        let queue = try DatabaseQueue(path: url.path)
        try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
        try queue.close()
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: url.path + suffix)) }
        #expect(!FileManager.default.fileExists(atPath: url.path + "-wal") && !FileManager.default.fileExists(atPath: url.path + "-shm"))
    }

    /// A store that stays open (the watching indexer) writes nothing once a newer pool has migrated its index.
    @Test func aStoreOpenWhenANewerPoolMigratesWritesNothingMore() throws {
        let url = temporaryURL("newer-while-open")
        let store = try PhotoStore(url: url, signature: "test")
        let newer = try DatabaseQueue(path: url.path)
        try newer.write { try $0.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99 from a newer pool')") }

        #expect(throws: IndexError.newerIndex) {
            _ = try store.sync([record("1")], source: "a")
        }
        #expect(try newer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM photo") } == 0)
    }

    /// Reading tables a newer pool reshaped fails as a generic storage error, so reads are refused too.
    @Test func aStoreOpenWhenANewerPoolMigratesRefusesReads() throws {
        let url = temporaryURL("newer-read")
        let store = try PhotoStore(url: url, signature: "test")
        let newer = try DatabaseQueue(path: url.path)
        try newer.write { try $0.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99 from a newer pool')") }

        #expect(throws: IndexError.newerIndex) {
            _ = try store.progress()
        }
    }

    private func writeOldIndex(at url: URL) throws {
        let queue = try DatabaseQueue(path: url.path)
        try PhotoStore.migrator.migrate(queue, upTo: "v9 text")
        try queue.write { db in
            for (row, id, failure) in [(1, "embedded", nil), (2, "failed", "embedding failed"), (3, "pending", nil)] as [(Int, String, String?)] {
                try db.execute(sql: """
                    INSERT INTO photo (rowid, localIdentifier, source, contentSignature, creationDate, kind, isScreenshot, isFavorite,
                                       pixelWidth, pixelHeight, duration, embedFailure)
                    VALUES (?, ?, 'a', '1', ?, 'photo', 0, 0, 10, 10, 0, ?)
                    """, arguments: [row, id, Double(row), failure])
            }
            try db.execute(sql: "INSERT INTO embedding (photoID, signature, vector) VALUES (1, 'test', ?)", arguments: [VectorCoding.encode([1, 0])])
        }
    }
}
