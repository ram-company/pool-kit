import Foundation
import GRDB
@_spi(PoolCLI) import PoolCategories
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
@_spi(PoolCLI) import PoolPlaces
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolSources
import Testing

/// `Resources/index-before-move.sqlite` was written by the store while it was still in the pool CLI,
/// then checkpointed and vacuumed with sqlite3: five photos in two sources, two vectors, a failure,
/// an unavailable photo, a video frame, an album, events, a place, read text, a description,
/// a category, a creator, a named face and the people state.
@Suite struct OldIndexTests {
    private func copyOfOldIndex() throws -> URL {
        let fixture = try #require(Bundle.module.url(forResource: "index-before-move", withExtension: "sqlite"))
        let folder = temporaryURL("old-index")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: PhotoStore.fileName)
        try FileManager.default.copyItem(at: fixture, to: url)
        return url
    }

    /// Every table, index and trigger as SQLite recorded it, then the migrations; read in a transaction that writes nothing.
    private func schema(at url: URL) throws -> [String] {
        try DatabaseQueue(path: url.path).read { db in
            try String.fetchAll(db, sql: "SELECT type || ' ' || name || ': ' || COALESCE(sql, '') FROM sqlite_master ORDER BY name")
                + String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
    }

    @Test func theFilesAndTheLockKeepTheirNames() {
        #expect(PhotoStore.fileName == "index.sqlite")
        #expect(PhotoStore.companionSuffixes == ["-wal", "-shm", ".lock", ".vectors", ".vectors.new", ".vectors.lock"])
        #expect(IndexLock.suffix == ".lock")
    }

    @Test func anIndexWrittenBeforeTheMoveIsReadAsItWasWritten() throws {
        let url = try copyOfOldIndex()
        #expect(PhotoStore.isPoolIndex(at: url))
        let before = try schema(at: url)
        let store = try PhotoStore(url: url, signature: "siglip2-test")

        #expect(try store.sources() == ["a", "b"])
        #expect(try store.progress() == IndexProgress(total: 5, embedded: 2, failed: 2, located: 1))
        #expect(try store.pendingEmbeddings(after: nil, limit: 10).map(\.record.id) == ["clip"])
        #expect(try store.vector(for: "beach") == [0.5, -0.25, 1])
        #expect(try store.vector(for: "receipt") == [0, 1, 0])
        #expect(try store.frameProgress() == FrameProgress(videos: 1, indexed: 1, unreadable: 0, frames: 1))

        let beach = try #require(try store.records(ids: ["beach"]).first)
        #expect(beach.location == Coordinate(latitude: 41.69411, longitude: 44.83368))
        #expect((beach.isFavorite, beach.caption, beach.keywords, beach.rating) == (true, "Old town walk", ["walk", "old town"], 4))
        #expect(beach.place == "Tbilisi, Georgia")
        #expect(try store.storedDetails(source: "a").keys.sorted() == ["beach", "clip", "dark", "receipt"])

        let albums = try store.albums()
        #expect(albums.map { "\($0.source) \($0.id) \($0.title) \($0.kind.rawValue) \($0.count)" } == ["a album-1 Trips album 2"])
        #expect(try store.events(PhotoQuery(), limit: 10).totalCount == 5)
        #expect(try store.places(PhotoQuery(), limit: 10).places.map { "\($0.name) \($0.count)" } == ["Tbilisi 1"])

        var query = PhotoQuery()
        query.places = ["Тбилиси"]
        var found = [String]()
        try store.scan(try store.settled(query), withVectors: false) { record, _ in found.append(record.id) }
        #expect(found == ["beach"])

        #expect(try store.wordRanks(for: ["coffee"], limit: 5) == ["receipt": 1])
        #expect(try store.wordRanks(for: ["sunny"], limit: 5) == ["beach": 1])
        #expect(try store.categories(minimumSize: 1).map { "\($0.category) \($0.count)" } == ["Receipt 1"])
        #expect(try store.creatorProgress() == CreatorProgress(read: 1, found: 1))
        #expect(try store.namedFaces().map { "\($0.face.name) \($0.face.photo)" } == ["Nino beach"])
        #expect(try store.peopleState() == ["source": "apple-faceprint", "revision": "1"])

        // Opening ran only the migrations made since the move, which add tables and change none.
        let after = try schema(at: url)
        #expect(Set(before).isSubset(of: after))
        #expect(Set(after).subtracting(before) == [
            "table source_position: CREATE TABLE source_position (source TEXT PRIMARY KEY, position BLOB NOT NULL) WITHOUT ROWID",
            "v16 source positions",
            "table watch: CREATE TABLE \"watch\" (\n    id TEXT PRIMARY KEY,\n    text TEXT NOT NULL,\n    kind TEXT NOT NULL,\n    minimumScore REAL,\n"
                + "    since REAL NOT NULL\n) WITHOUT ROWID",
            "table watch_pending: CREATE TABLE watch_pending (photoID INTEGER PRIMARY KEY REFERENCES photo(rowid) ON DELETE CASCADE)",
            "table watch_match: CREATE TABLE watch_match (\n    id TEXT PRIMARY KEY,\n    watch TEXT NOT NULL REFERENCES watch(id) ON DELETE CASCADE,\n"
                + "    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,\n    score REAL NOT NULL,\n    foundAt REAL NOT NULL,\n"
                + "    read INTEGER NOT NULL DEFAULT 0,\n    UNIQUE (watch, photoID)\n)",
            "index sqlite_autoindex_watch_match_1: ", "index sqlite_autoindex_watch_match_2: ",
            "index watch_match_found: CREATE INDEX watch_match_found ON watch_match(watch, foundAt)",
            "index watch_match_photo: CREATE INDEX watch_match_photo ON watch_match(photoID)",
            "v17 watches",
            "v18 watch sensitivity columns",
            "table photo_first_stored: CREATE TABLE photo_first_stored (photoID INTEGER PRIMARY KEY REFERENCES photo(rowid) ON DELETE CASCADE, at REAL NOT NULL)",
            "table source_listed: CREATE TABLE source_listed (source TEXT PRIMARY KEY) WITHOUT ROWID",
            "v19 photo first stored",
            "table listing_reach: CREATE TABLE listing_reach (source TEXT PRIMARY KEY, after REAL, expected INTEGER) WITHOUT ROWID",
            "v20 listing reach",
            "table vector_mark: CREATE TABLE vector_mark (id INTEGER PRIMARY KEY CHECK (id = 0), mark INTEGER NOT NULL, removed INTEGER NOT NULL)",
            "table vector_token: CREATE TABLE vector_token (\n    signature TEXT NOT NULL,\n    photoID INTEGER NOT NULL,\n    token INTEGER NOT NULL,\n"
                + "    PRIMARY KEY (signature, photoID)\n) WITHOUT ROWID",
            "trigger embedding_stored: CREATE TRIGGER embedding_stored AFTER INSERT ON embedding BEGIN\n    UPDATE vector_mark SET mark = random();\n"
                + "    INSERT OR REPLACE INTO vector_token VALUES (NEW.signature, NEW.photoID, random());\nEND",
            "trigger embedding_changed: CREATE TRIGGER embedding_changed AFTER UPDATE ON embedding BEGIN\n    UPDATE vector_mark SET mark = random();\n"
                + "    DELETE FROM vector_token WHERE signature = OLD.signature AND photoID = OLD.photoID;\n"
                + "    INSERT OR REPLACE INTO vector_token VALUES (NEW.signature, NEW.photoID, random());\nEND",
            "trigger embedding_removed: CREATE TRIGGER embedding_removed AFTER DELETE ON embedding BEGIN\n"
                + "    UPDATE vector_mark SET mark = random(), removed = removed + 1;\n"
                + "    DELETE FROM vector_token WHERE signature = OLD.signature AND photoID = OLD.photoID;\nEND",
            "v21 vector marks",
        ])
    }

    /// The migrations still make, statement for statement, the schema the store made before it moved,
    /// and the ones made since bring an old index to a new one's.
    @Test func aNewIndexHasTheSchemaOfOneWrittenBeforeTheMove() throws {
        let old = try copyOfOldIndex()
        _ = try PhotoStore(url: old, signature: "test")
        let new = temporaryURL("new-index")
        _ = try PhotoStore(url: new, signature: "test")
        #expect(try schema(at: new) == schema(at: old))
    }

    @Test func vectorsRoundTripThroughHalfFloats() {
        let vector: [Float] = [0.25, -0.5, 0.125, 1]
        #expect(VectorCoding.decode(VectorCoding.encode(vector)) == vector)
    }
}
