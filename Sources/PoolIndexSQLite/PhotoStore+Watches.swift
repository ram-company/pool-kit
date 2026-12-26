public import Foundation
internal import GRDB
@_spi(PoolCLI) public import PoolIndex
public import PoolSources

extension PhotoStore: WatchIndex {
    static func registerWatches(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v17 watches") { db in
            try db.execute(sql: """
                CREATE TABLE watch (
                    id TEXT PRIMARY KEY,
                    text TEXT NOT NULL,
                    sensitivity TEXT NOT NULL,
                    since REAL NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE watch_pending (photoID INTEGER PRIMARY KEY REFERENCES photo(rowid) ON DELETE CASCADE);
                CREATE TABLE watch_match (
                    id TEXT PRIMARY KEY,
                    watch TEXT NOT NULL REFERENCES watch(id) ON DELETE CASCADE,
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    score REAL NOT NULL,
                    foundAt REAL NOT NULL,
                    read INTEGER NOT NULL DEFAULT 0,
                    UNIQUE (watch, photoID)
                );
                CREATE INDEX watch_match_found ON watch_match(watch, foundAt);
                CREATE INDEX watch_match_photo ON watch_match(photoID);
                """)
        }
        // The first form kept the sensitivity as Swift's encoding of the enum; the file keeps a kind and a score.
        migrator.registerMigration("v18 watch sensitivity columns") { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, text, sensitivity, since FROM watch")
            try db.execute(sql: """
                CREATE TABLE watch_columns (
                    id TEXT PRIMARY KEY,
                    text TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    minimumScore REAL,
                    since REAL NOT NULL
                ) WITHOUT ROWID
                """)
            for row in rows {
                let sensitivity = try JSONDecoder().decode(WatchSensitivity.self, from: Data((row["sensitivity"] as String).utf8))
                let (kind, score) = Self.columns(sensitivity)
                try db.execute(
                    sql: "INSERT INTO watch_columns (id, text, kind, minimumScore, since) VALUES (?, ?, ?, ?, ?)",
                    arguments: [row["id"] as String, row["text"] as String, kind, score, row["since"] as Double])
            }
            try db.execute(sql: "DROP TABLE watch")
            try db.execute(sql: "ALTER TABLE watch_columns RENAME TO watch")
        }
        // A photo with no added date joined the library when a listing after its source's first one stored it.
        migrator.registerMigration("v19 photo first stored") { db in
            try db.execute(sql: """
                CREATE TABLE photo_first_stored (photoID INTEGER PRIMARY KEY REFERENCES photo(rowid) ON DELETE CASCADE, at REAL NOT NULL);
                CREATE TABLE source_listed (source TEXT PRIMARY KEY) WITHOUT ROWID;
                INSERT INTO source_listed SELECT DISTINCT source FROM photo;
                """)
        }
    }

    private static func columns(_ sensitivity: WatchSensitivity) -> (kind: String, minimumScore: Double?) {
        switch sensitivity {
        case .strict: ("strict", nil)
        case .standard: ("standard", nil)
        case .loose: ("loose", nil)
        case .minimumScore(let score): ("minimum_score", score)
        }
    }

    private static func sensitivity(kind: String, minimumScore: Double?) throws(IndexError) -> WatchSensitivity {
        switch (kind, minimumScore) {
        case ("strict", _): return .strict
        case ("standard", _): return .standard
        case ("loose", _): return .loose
        case ("minimum_score", let score?): return .minimumScore(score)
        default: throw .storage("A watch's sensitivity is not one this version knows: \(kind).")
        }
    }

    /// Called in the commit that stores a batch of vectors: checks once per transaction whether any watch exists.
    static func awaitWatches(_ rowIDs: [Int64], _ db: Database) throws {
        guard !rowIDs.isEmpty, try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM watch)") == true else { return }
        let statement = try db.cachedStatement(sql: "INSERT OR IGNORE INTO watch_pending (photoID) SELECT rowid FROM photo WHERE rowid = ?")
        for rowID in rowIDs { try statement.execute(arguments: [rowID]) }
    }

    public func watches() throws(IndexError) -> [Watch] {
        let rows = try read { db in try Row.fetchAll(db, sql: "SELECT * FROM watch ORDER BY id") }
        var watches = [Watch]()
        for row in rows {
            let sensitivity = try Self.sensitivity(kind: row["kind"], minimumScore: row["minimumScore"])
            watches.append(Watch(id: row["id"], text: row["text"], sensitivity: sensitivity, since: Date(timeIntervalSince1970: row["since"])))
        }
        return watches
    }

    public func saveWatches(_ watches: [Watch]) throws(IndexError) {
        try write { db in
            for watch in watches {
                let (kind, score) = Self.columns(watch.sensitivity)
                try db.execute(sql: """
                    INSERT INTO watch (id, text, kind, minimumScore, since) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET text = excluded.text, kind = excluded.kind, minimumScore = excluded.minimumScore
                    """, arguments: [watch.id, watch.text, kind, score, watch.since.timeIntervalSince1970])
            }
        }
    }

    public func removeWatch(_ id: String) throws(IndexError) {
        try write { db in
            try db.execute(sql: "DELETE FROM watch WHERE id = ?", arguments: [id])
            // Photos wait only while a watch is stored.
            try db.execute(sql: "DELETE FROM watch_pending WHERE NOT EXISTS (SELECT 1 FROM watch)")
        }
    }

    public func photosAwaitingWatches(limit: Int, vectors: Bool) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, firstStored: Date?, vector: [Float]?)] {
        return try read { db in
            try Row.fetchAll(db, sql: """
                SELECT photo.*, photo_first_stored.at AS firstStored, \(vectors ? "embedding.vector" : "NULL") AS watchVector FROM watch_pending
                JOIN photo ON photo.rowid = watch_pending.photoID
                LEFT JOIN photo_first_stored ON photo_first_stored.photoID = photo.rowid
                LEFT JOIN embedding ON ? AND embedding.photoID = photo.rowid AND embedding.signature = ?
                ORDER BY watch_pending.photoID LIMIT ?
                """, arguments: [vectors, signature, limit]).map { row in
                (
                    row["rowid"], Self.record(row), (row["firstStored"] as Double?).map(Date.init(timeIntervalSince1970:)),
                    (row["watchVector"] as Data?).map(VectorCoding.decode)
                )
            }
        }
    }

    public func saveWatchMatches(
        _ matches: [(id: String, watch: String, rowID: Int64, score: Double)], evaluated: [Int64], foundAt: Date, keeping: Int,
    ) throws(IndexError) {
        try write { db in
            for match in matches {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO watch_match (id, watch, photoID, score, foundAt)
                    SELECT ?, ?, ?, ?, ? \(Self.whilePhotoIsHeld) AND EXISTS (SELECT 1 FROM watch WHERE id = ?)
                    """, arguments: [match.id, match.watch, match.rowID, match.score, foundAt.timeIntervalSince1970, match.rowID, match.watch])
            }
            let done = try db.cachedStatement(sql: "DELETE FROM watch_pending WHERE photoID = ?")
            for rowID in evaluated { try done.execute(arguments: [rowID]) }
            for watch in Set(matches.map(\.watch)) {
                try db.execute(sql: """
                    DELETE FROM watch_match WHERE watch = ? AND id NOT IN (
                        SELECT id FROM watch_match WHERE watch = ? ORDER BY foundAt DESC, rowid DESC LIMIT ?)
                    """, arguments: [watch, watch, keeping])
            }
        }
    }

    public func watchMatches(_ watch: String, unreadOnly: Bool) throws(IndexError) -> [WatchMatch] {
        return try read { db in
            try Row.fetchAll(db, sql: """
                SELECT photo.*, watch_match.id AS matchID, watch_match.score AS matchScore, watch_match.foundAt AS matchFoundAt
                FROM watch_match JOIN photo ON photo.rowid = watch_match.photoID
                WHERE watch_match.watch = ? \(unreadOnly ? "AND watch_match.read = 0" : "")
                ORDER BY watch_match.foundAt DESC, watch_match.rowid DESC
                """, arguments: [watch]).map { row in
                WatchMatch(
                    id: row["matchID"], watch: watch, photo: Self.record(row), score: row["matchScore"],
                    foundAt: Date(timeIntervalSince1970: row["matchFoundAt"]))
            }
        }
    }

    public func markWatchMatchesRead(_ ids: [String]) throws(IndexError) {
        guard !ids.isEmpty else { return }
        try write { db in
            try db.execute(sql: "UPDATE watch_match SET read = 1 WHERE id IN (\(databaseQuestionMarks(count: ids.count)))", arguments: StatementArguments(ids))
        }
    }

}
