public import Foundation
internal import GRDB
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) public import PoolPeople
@_spi(PoolCLI) public import PoolPlaces
public import PoolSearch
public import PoolSources
internal import SQLite3
import Synchronization

extension PhotoRecord {
    /// Everything but the pixels; a different signature updates the row without re-embedding.
    var metaSignature: String {
        [
            "\(traits.rawValue)", contentType ?? "", caption ?? "", keywords.joined(separator: ","),
            rating.map(String.init) ?? "", addedDate.map { "\(Int($0.timeIntervalSince1970))" } ?? "",
            "\(isFavorite)", "\(location?.latitude ?? 0),\(location?.longitude ?? 0)",
        ].joined(separator: "|")
    }
}

extension String {
    /// Album titles compare as the people record compares names.
    var nameKey: String { PeopleNames.key(self) }
}

/// The index: one SQLite file with photo metadata, an R*Tree of locations, and one SigLIP vector
/// per photo, stored as half floats. GRDB serializes writes and reads run concurrently in WAL mode.
@_spi(PoolCLI) public final class PhotoStore: Sendable {
    let pool: DatabasePool
    /// The model signature vectors were made with; a different model re-embeds everything.
    let signature: String
    /// Where what the person said about people is kept; the names in `PhotoQuery.people` are read from it.
    public let people: any PeopleStore
    /// Which names in `PhotoQuery.places` are a country's.
    let countries: any CountryLookup
    /// Every category a labeler can give: a filter may name one before any photo has it.
    let categoryNames: Set<String>
    /// The source whose photos record the app that made them.
    let creatorSource: String
    /// Set once by `stopWriting()`: every statement after it fails, and one running is rolled back.
    private let stopping: Stopping

    public static let fileName = "index.sqlite"
    /// What SQLite in WAL mode and the index lock write beside the index, under its name.
    public static let companionSuffixes = ["-wal", "-shm", IndexLock.suffix]

    /// Whether `url` is an index pool made: a SQLite file whose migration records hold pool's own.
    /// Read-only, like `isNewer`; an unreadable or foreign file is not one.
    public static func isPoolIndex(at url: URL) -> Bool {
        guard SQLiteFile.isRegularFile(url), let handle = FileHandle(forReadingAtPath: url.path) else { return false }
        let header = try? handle.read(upToCount: 16)
        try? handle.close()
        guard header == Data("SQLite format 3\0".utf8), let first = migrator.migrations.first,
              let proof = proofTables, let recorded = try? SQLiteFile.recorded(at: url) else { return false }
        return recorded.migrations.contains(first) && proof.isSubset(of: recorded.tables)
    }

    /// The tables pool's first migration makes, which every index of every build has; derived by
    /// running that migration on an empty database, so the schema code stays the one source.
    static let proofTables: Set<String>? = {
        guard let first = migrator.migrations.first, let queue = try? DatabaseQueue(), (try? migrator.migrate(queue, upTo: first)) != nil else { return nil }
        return try? queue.read { db in
            Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"))
                .subtracting([SQLiteFile.migrationsTable])
        }
    }()

    /// With `readOnly` the index is neither made nor migrated and no connection can write: an index
    /// that does not exist yet, or that waits for a migration, is a `.storage` error.
    public init(
        url: URL, signature: String, people: any PeopleStore, countries: any CountryLookup, categoryNames: Set<String>, creatorSource: String,
        readOnly: Bool = false,
    ) throws(IndexError) {
        self.signature = signature
        self.people = people
        self.countries = countries
        self.categoryNames = categoryNames
        self.creatorSource = creatorSource
        let stopping = Self.opening?.stopping ?? Stopping()
        self.stopping = stopping
        // Tables a newer pool reshaped must be neither read nor written by this one.
        try Self.requireKnownVersion(at: url)
        let newerAtOpen: Bool
        do {
            if readOnly {
                guard FileManager.default.fileExists(atPath: url.path) else { throw IndexError.storage("No index at \(url.path) yet: a pass makes it.") }
            } else {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            var configuration = Configuration()
            configuration.readonly = readOnly
            configuration.foreignKeysEnabled = true
            // A search may run while the background indexer writes. The wait ends at once when writing stops.
            let busy: Database.BusyCallback = { tries in
                guard !stopping.isSet, !stopping.isHurried, tries < (stopping.isOpening ? Self.openingBusyTries : Self.busyTries) else { return false }
                usleep(Self.busyPause)
                return true
            }
            configuration.busyMode = .callback(busy)
            // SQLite's own lower() folds ASCII only and knows nothing of composed letters.
            configuration.prepareDatabase { db in
                #if os(macOS)
                // Mapped, a search of 50,000 photos took 10 ms instead of 26 on a Mac; writing gained nothing. Not on a
                // phone until measured there: a failed read of a mapped page ends the process, and each reader maps.
                if db.configuration.readonly { try db.execute(sql: "PRAGMA mmap_size = \(Self.readerMappedBytes)") }
                #endif
                db.add(function: DatabaseFunction("name_key", argumentCount: 1, pure: true) { values in
                    String.fromDatabaseValue(values[0])?.nameKey
                })
                stopping.watch(db.sqliteConnection)
            }
            pool = try DatabasePool(path: url.path, configuration: configuration)
            if !readOnly {
                // Measured on 100,000 photos: a pass wrote 5.4 GB copying every 1,000 pages, 3.8 GB at 10,000.
                try pool.writeWithoutTransaction { db in
                    try db.execute(sql: "PRAGMA wal_autocheckpoint = \(Self.walPagesBeforeCopy)")
                    try db.execute(sql: "PRAGMA journal_size_limit = \(Self.walBytesKept)")
                    // A power cut may drop the last commits but never tears one; each batch commits with its position.
                    try db.execute(sql: "PRAGMA synchronous = NORMAL")
                }
            }
            // A newer pool may have migrated the index between the read-only check and this open.
            newerAtOpen = try pool.read(Self.isNewer)
            if readOnly {
                if !newerAtOpen, try !pool.read(Self.migrator.hasCompletedMigrations) {
                    throw IndexError.storage("The index waits for a migration that only a pass makes.")
                }
            } else if !newerAtOpen, try !pool.read(Self.migrator.hasCompletedMigrations) {
                do {
                    try Self.migrator.migrate(pool)
                } catch {
                    guard !stopping.isSet else { throw error }
                    // Another process (the background indexer) may have applied the same migration
                    // between this one's check and its write; its result is final, so check again.
                    try Self.migrator.migrate(pool)
                }
            }
        } catch let error as IndexError {
            throw error
        } catch {
            throw Self.storageFailure(error)
        }
        guard !newerAtOpen else { throw .newerIndex }
        stopping.opened()
    }

    /// Pages the write-ahead log holds before the writer copies them into the index: about 40 MB.
    static let walPagesBeforeCopy = 10_000
    /// What the log file is cut back to when the writer starts it over after a copy.
    static let walBytesKept = 4 * 1_048_576

    #if os(macOS)
    /// The most a reading connection maps of the index, about 100,000 photos' worth; the rest is read as before.
    static let readerMappedBytes = 256 * 1_048_576
    #endif

    /// Opening waits at most 2 s for another writer: nothing can stop it before the store exists.
    static let openingBusyTries = 200
    /// 3,000 tries 10 ms apart: the 30 s a write waited for another before.
    static let busyTries = 3_000
    static let busyPause: useconds_t = 10_000

    /// Ends this store's writing for good: a running statement is interrupted and its transaction
    /// rolled back, a wait for another writer ends, and every later statement fails at once. A pass
    /// that is told to stop calls it, so the database is free a moment later whatever it was doing.
    /// Copies the write-ahead log into the index and empties the log file, for a host that keeps the store
    /// open between passes (SQLite empties it on close). Best effort: a reader or writer holding the log
    /// back leaves it as it is, and nothing waits.
    public func reclaimLog() {
        stopping.hurry(true)
        defer { stopping.hurry(false) }
        _ = try? pool.writeWithoutTransaction { db in try db.checkpoint(.truncate) }
    }

    public func stopWriting() {
        stopping.set()
        pool.interrupt()
    }

    /// Throws `.newerIndex` when a newer pool migrated the index; opens nothing else and writes nothing.
    public static func requireKnownVersion(at url: URL) throws(IndexError) {
        let newer: Bool
        do {
            newer = try isNewer(at: url)
        } catch {
            throw Self.storageFailure(error)
        }
        guard !newer else { throw .newerIndex }
    }

    /// Read-only, because opening a `DatabasePool` writes to the file when it sets up WAL.
    /// Through `SQLiteFile`, so an index whose `-wal` and `-shm` are gone (a backup of the main file,
    /// a copy to another Mac) is read rather than refused, and nothing is created beside it.
    static func isNewer(at url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let known = Set(migrator.migrations)
        return try SQLiteFile.recorded(at: url).migrations.contains { !known.contains($0) }
    }

    /// Whether the index records a migration this build does not know: a newer pool migrated it.
    static func isNewer(_ db: Database) throws -> Bool {
        try migrator.hasBeenSuperseded(db)
    }

    /// The longest reason a storage failure carries, in characters.
    static let storageReasonLimit = 300

    /// The one place a database or file failure becomes the index's error: SQLite's own words without
    /// the statement, which may hold search text and run to tens of kilobytes, cut to a few lines.
    static func storageFailure(_ error: any Error) -> IndexError {
        let reason = (error as? DatabaseError).map { "SQLite error \($0.resultCode.rawValue): \($0.message ?? "no message")" }
            ?? error.localizedDescription
        guard reason.count > storageReasonLimit else { return .storage(reason) }
        return .storage(String(reason.prefix(storageReasonLimit - 1)) + "…")
    }

    /// Every read and write goes through these two: a database error becomes `.storage`, and a
    /// `IndexError` thrown inside keeps its own code.
    func read<T>(_ body: (Database) throws -> T) throws(IndexError) -> T {
        do {
            return try pool.read { db in
                // Tables a newer pool reshaped fail in ways that would read as a storage error.
                guard try !Self.isNewer(db) else { throw IndexError.newerIndex }
                return try body(db)
            }
        } catch let error as IndexError {
            throw error
        } catch {
            if stopping.isSet { throw .cancelled }
            throw Self.storageFailure(error)
        }
    }

    func write<T>(_ body: (Database) throws -> T) throws(IndexError) -> T {
        guard !stopping.isSet else { throw .cancelled }
        do {
            return try pool.write { db in
                // A store kept open (the watching indexer) stops writing once a newer pool migrates the index.
                guard try !Self.isNewer(db) else { throw IndexError.newerIndex }
                let result = try body(db)
                // A stop between statements: rolled back rather than committed.
                guard !stopping.isSet else { throw IndexError.cancelled }
                return result
            }
        } catch let error as IndexError {
            throw error
        } catch {
            if stopping.isSet { throw .cancelled }
            throw Self.storageFailure(error)
        }
    }

    /// The folded parts of a place as typed: "Springfield, Illinois" is two.
    static func placeKeys(_ name: String) -> [String] {
        name.split(separator: ",").map { Places.key(String($0)) }.filter { !$0.isEmpty }
    }

    /// Stored with a failure no model can get past.
    static let unavailable = "unavailable"

    /// How many photos have a vector from the model with this signature.
    public func vectorCount(signature: String) throws(IndexError) -> Int {
        return try read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM embedding WHERE signature = ?", arguments: [signature]) ?? 0
        }
    }

    /// The slow-to-read details of one source's photos, by id, so a sync can skip reading them again.
    /// Only photos a listing that reads details has seen: before macOS 27 Photos gave none.
    public func storedDetails(source: String) throws(IndexError) -> [String: StoredDetails] {
        return try read { db in
            var details = [String: StoredDetails]()
            let rows = try Row.fetchCursor(
                db, sql: "SELECT localIdentifier, modificationDate, caption, keywords, rating FROM photo WHERE source = ? AND detailsRead = 1", arguments: [source])
            while let row = try rows.next() {
                details[row[0]] = StoredDetails(
                    modificationDate: (row[1] as Double?).map(Date.init(timeIntervalSince1970:)), caption: row[2],
                    keywords: (row[3] as String?)?.split(separator: "\n").map(String.init) ?? [], rating: row[4],
                )
            }
            return details
        }
    }

    /// After a sync from a listing that read every photo's details.
    public func markDetailsRead(source: String) throws(IndexError) {
        try write { db in try db.execute(sql: "UPDATE photo SET detailsRead = 1 WHERE source = ? AND detailsRead = 0", arguments: [source]) }
    }

    public func photoIDs(source: String) throws(IndexError) -> Set<String> {
        try read { db in Set(try String.fetchAll(db, sql: "SELECT localIdentifier FROM photo WHERE source = ?", arguments: [source])) }
    }

    public func keepOnly(_ ids: Set<String>, source: String) throws(IndexError) -> Int {
        try write { db in
            let held = try Row.fetchAll(db, sql: "SELECT rowid, localIdentifier, creationDate FROM photo WHERE source = ?", arguments: [source])
            let leaving = held.filter { !ids.contains($0["localIdentifier"]) }
            let gone: [Int64] = leaving.map { $0["rowid"] }
            guard !gone.isEmpty else { return 0 }
            var touched = Set<Int64>()
            for rowID in gone {
                touched.formUnion(try Int64.fetchAll(db, sql: "SELECT albumID FROM album_photo WHERE photoID = ?", arguments: [rowID]))
                try db.execute(sql: "DELETE FROM photo WHERE rowid = ?", arguments: [rowID])
            }
            // Only albums these photos emptied: a person's own empty album stays.
            for album in touched {
                try db.execute(sql: "DELETE FROM album WHERE rowid = ? AND NOT EXISTS (SELECT 1 FROM album_photo WHERE albumID = ?)", arguments: [album, album])
            }
            try db.execute(sql: "DELETE FROM place WHERE id NOT IN (SELECT placeID FROM photo WHERE placeID IS NOT NULL)")
            // Events hold dated photos only.
            if leaving.contains(where: { ($0["creationDate"] as Double?) != nil }) { try Self.regroupEvents(db) }
            return gone.count
        }
    }

    // MARK: Sync

    /// Makes one source's photos match what it lists: inserts new photos, updates changed metadata in
    /// place, re-embeds photos whose pixels changed, deletes photos that are gone (their vectors and
    /// locations go with them). Other sources' photos are untouched.
    /// `saved` counts each photo listed, each photo gone and the commit as its rows.
    public func sync(_ records: [PhotoRecord], source: String, position: Data?, saved: LibrarySaving = .ignored) throws(IndexError) -> SyncSummary {
        var rows = records.count + 1
        let summary = try write { db in
            saved.row(0, of: rows)
            let existing = try Self.held(db, source: source, ids: nil)
            let listedIDs = Set(records.map(\.id))
            let gone = existing.keys.filter { !listedIDs.contains($0) }
            rows = records.count + gone.count + 1
            let total = rows
            // A first listing is what was already there; one with a history position is a first or a catch-up.
            let listed = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM source_listed WHERE source = ?)", arguments: [source]) ?? false
            let firstStored = !listed || position != nil ? nil : Date()
            try db.execute(sql: "INSERT OR IGNORE INTO source_listed (source) VALUES (?)", arguments: [source])
            var inserted = 0, updated = 0
            for (index, record) in records.enumerated() {
                switch try Self.settle(record, held: existing[record.id], firstStored: firstStored, db: db) {
                case .inserted: inserted += 1
                case .updated, .repixeled: updated += 1
                case .unchanged: break
                }
                saved.row(index + 1, of: total)
            }
            for (index, id) in gone.enumerated() {
                try db.execute(sql: "DELETE FROM photo WHERE localIdentifier = ? AND source = ?", arguments: [id, source])
                saved.row(records.count + index + 1, of: total)
            }
            try Self.savePosition(position, source: source, db: db)
            try db.execute(sql: "DELETE FROM listing_reach WHERE source = ?", arguments: [source])
            return SyncSummary(inserted: inserted, updated: updated, deleted: gone.count, total: records.count)
        }
        saved.row(rows, of: rows)
        return summary
    }

    /// Settles photos a first listing has read before it ends, with how far it has got. Nothing is removed, and a
    /// source whose whole listing is saved keeps no reach: it is whole.
    public func addListed(_ records: [PhotoRecord], source: String, reach: ListingReach.Open?) throws(IndexError) -> ListedSummary {
        try write { db in
            let existing = try Self.held(db, source: source, ids: records.map(\.id))
            var summary = ListedSummary()
            for record in records {
                switch try Self.settle(record, held: existing[record.id], firstStored: nil, db: db) {
                case .inserted: summary.inserted += 1
                case .updated: summary.updated += 1
                case .repixeled(let rowID):
                    summary.updated += 1
                    summary.repixeled[rowID] = record.contentSignature
                case .unchanged: break
                }
            }
            if let reach, try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM source_listed WHERE source = ?)", arguments: [source]) != true {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO listing_reach (source, after, expected) VALUES (?, ?, ?)",
                    arguments: [source, reach.after?.timeIntervalSince1970, reach.expected])
            }
            return summary
        }
    }

    public func listingReach(source: String) throws(IndexError) -> ListingReach {
        try read { db in
            if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM source_listed WHERE source = ?)", arguments: [source]) == true { return .whole }
            guard let row = try Row.fetchOne(db, sql: "SELECT after, expected FROM listing_reach WHERE source = ?", arguments: [source]) else { return .none }
            return .open(ListingReach.Open(after: (row["after"] as Double?).map(Date.init(timeIntervalSince1970:)), expected: row["expected"]))
        }
    }

    /// The photos first listings still under way have counted and not yet handed over. At least one for each, also
    /// when its source cannot count ahead or has grown since: an index is not complete before its listing is whole.
    static func unlisted(_ db: Database) throws -> Int {
        var unlisted = 0
        for row in try Row.fetchAll(db, sql: "SELECT source, expected FROM listing_reach") {
            let held = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo WHERE source = ?", arguments: [row["source"] as String]) ?? 0
            unlisted += max(1, ((row["expected"] as Int?) ?? 0) - held)
        }
        return unlisted
    }

    public func changePosition(source: String) throws(IndexError) -> Data? {
        try read { db in try Data.fetchOne(db, sql: "SELECT position FROM source_position WHERE source = ?", arguments: [source]) }
    }

    public func apply(_ changes: SourceChanges, source: String) throws(IndexError) -> SyncSummary? {
        try write { db in
            let existing = try Self.held(db, source: source, ids: changes.changed.map(\.id) + changes.removed)
            let elsewhere = try Self.heldElsewhere(db, source: source, ids: changes.changed.map(\.id))
            let gone = changes.removed.filter { existing[$0] != nil }
            let arriving = changes.changed.count { existing[$0.id] == nil && !elsewhere.contains($0.id) }
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo WHERE source = ?", arguments: [source]) ?? 0
            // The history left something out: a whole listing settles it.
            guard count - gone.count + arriving == changes.total else { return nil }
            var inserted = 0, updated = 0
            let firstStored = Date()
            for record in changes.changed {
                switch try Self.settle(record, held: existing[record.id], firstStored: firstStored, db: db) {
                case .inserted: inserted += 1
                case .updated, .repixeled: updated += 1
                case .unchanged: break
                }
            }
            for id in gone {
                try db.execute(sql: "DELETE FROM photo WHERE localIdentifier = ? AND source = ?", arguments: [id, source])
            }
            try Self.savePosition(changes.position, source: source, db: db)
            return SyncSummary(inserted: inserted, updated: updated, deleted: gone.count, total: changes.total)
        }
    }

    private typealias Held = (rowID: Int64, modified: Double?, content: String, meta: String?)

    /// What the index holds of one source's photos, by id: all of them, or only `ids`.
    private static func held(_ db: Database, source: String, ids: [String]?) throws -> [String: Held] {
        var held = [String: Held]()
        let columns = "SELECT rowid, localIdentifier, modificationDate, contentSignature, metaSignature FROM photo WHERE"
        func add(_ rows: [Row]) {
            for row in rows { held[row["localIdentifier"]] = (row["rowid"], row["modificationDate"], row["contentSignature"], row["metaSignature"]) }
        }
        guard let ids else {
            add(try Row.fetchAll(db, sql: "\(columns) source = ?", arguments: [source]))
            return held
        }
        for chunk in Self.statements(of: ids) {
            // `+source`: without statistics SQLite takes the index on `source`, and reads every photo for each run of ids.
            add(try Row.fetchAll(db, sql: "\(columns) +source = ? AND localIdentifier IN (\(Self.marks(chunk.count)))", arguments: StatementArguments([source] + chunk)))
        }
        return held
    }

    /// The ids among `ids` another source already holds: `insert` leaves those alone.
    private static func heldElsewhere(_ db: Database, source: String, ids: [String]) throws -> Set<String> {
        var held = Set<String>()
        for chunk in Self.statements(of: ids) {
            held.formUnion(try String.fetchAll(
                db, sql: "SELECT localIdentifier FROM photo WHERE source != ? AND localIdentifier IN (\(Self.marks(chunk.count)))",
                arguments: StatementArguments([source] + chunk)))
        }
        return held
    }

    /// `ids` in runs short enough for one statement's bound values.
    private static func statements(of ids: [String]) -> [ArraySlice<String>] {
        stride(from: 0, to: ids.count, by: 500).map { ids[$0..<min($0 + 500, ids.count)] }
    }

    private static func marks(_ count: Int) -> String { Array(repeating: "?", count: count).joined(separator: ", ") }

    private enum Settled { case inserted, updated, repixeled(Int64), unchanged }

    /// One listed photo against its row: the vector and what was read from the pixels stay unless the pixels changed.
    private static func settle(_ record: PhotoRecord, held current: Held?, firstStored: Date?, db: Database) throws -> Settled {
        guard let current else { return try insert(record, firstStored: firstStored, db: db) ? .inserted : .unchanged }
        guard current.modified != record.modificationDate?.timeIntervalSince1970 || current.content != record.contentSignature
            || current.meta != record.metaSignature else { return .unchanged }
        try update(record, rowID: current.rowID, db: db)
        if current.content != record.contentSignature {
            try db.cachedStatement(sql: "DELETE FROM embedding WHERE photoID = ?").execute(arguments: [current.rowID])
            try db.cachedStatement(sql: "DELETE FROM photo_category WHERE photoID = ?").execute(arguments: [current.rowID])
            try db.cachedStatement(sql: "DELETE FROM photo_description WHERE photoID = ?").execute(arguments: [current.rowID])
            try db.cachedStatement(sql: "DELETE FROM video_frame WHERE photoID = ?").execute(arguments: [current.rowID])
            try db.cachedStatement(sql: "UPDATE photo SET framesIndexed = 0, textRead = 0 WHERE rowid = ?").execute(arguments: [current.rowID])
            try db.cachedStatement(sql: "DELETE FROM photo_text WHERE rowid = ?").execute(arguments: [current.rowID])
            try db.cachedStatement(sql: "DELETE FROM face WHERE photoID = ?").execute(arguments: [current.rowID])
            try db.cachedStatement(sql: "DELETE FROM face_pass WHERE photoID = ?").execute(arguments: [current.rowID])
            return .repixeled(current.rowID)
        }
        return .updated
    }

    private static func savePosition(_ position: Data?, source: String, db: Database) throws {
        guard let position else { return try db.execute(sql: "DELETE FROM source_position WHERE source = ?", arguments: [source]) }
        try db.execute(sql: "INSERT OR REPLACE INTO source_position (source, position) VALUES (?, ?)", arguments: [source, position])
    }

    static func update(_ record: PhotoRecord, rowID: Int64, db: Database) throws {
        try db.cachedStatement(
            sql: """
                UPDATE photo SET contentSignature = ?, creationDate = ?, modificationDate = ?, latitude = ?,
                                 longitude = ?,
                                 placeID = CASE WHEN latitude IS ? AND longitude IS ? THEN placeID END,
                                 placeName = CASE WHEN latitude IS ? AND longitude IS ? THEN placeName END,
                                 kind = ?, isScreenshot = ?, isFavorite = ?, pixelWidth = ?,
                                 pixelHeight = ?, duration = ?, traits = ?,
                                 contentType = ?, caption = ?, keywords = ?, rating = ?, addedDate = ?, metaSignature = ?
                WHERE rowid = ?
                """
        ).execute(
            arguments: [
                record.contentSignature, record.creationDate?.timeIntervalSince1970, record.modificationDate?.timeIntervalSince1970,
                record.location?.latitude, record.location?.longitude,
                record.location?.latitude, record.location?.longitude, record.location?.latitude, record.location?.longitude,
                record.kind.rawValue,
                record.isScreenshot, record.isFavorite, record.pixelWidth, record.pixelHeight, record.duration.seconds,
            ] + Self.metaArguments(record) + [rowID],
        )
        try db.cachedStatement(sql: "DELETE FROM embedding_failure WHERE photoID = ?").execute(arguments: [rowID])
        try db.cachedStatement(sql: "DELETE FROM photo_location WHERE id = ?").execute(arguments: [rowID])
        try insertLocation(record.location, rowID: rowID, db: db)
    }

    static func metaArguments(_ record: PhotoRecord) -> StatementArguments {
        [
            record.traits.rawValue, record.contentType, record.caption,
            record.keywords.isEmpty ? nil : record.keywords.joined(separator: "\n"), record.rating,
            record.addedDate?.timeIntervalSince1970, record.metaSignature,
        ]
    }

    static func insertLocation(_ location: Coordinate?, rowID: Int64, db: Database) throws {
        guard let location else { return }
        try db.cachedStatement(sql: "INSERT INTO photo_location VALUES (?, ?, ?, ?, ?)").execute(
            arguments: [rowID, location.latitude, location.latitude, location.longitude, location.longitude],
        )
    }

    /// Returns false when another source already holds this id, as a folder inside another folder does.
    @discardableResult
    static func insert(_ record: PhotoRecord, firstStored: Date? = nil, db: Database) throws -> Bool {
        try db.cachedStatement(
            sql: """
                INSERT INTO photo (localIdentifier, source, contentSignature, creationDate, modificationDate,
                                   latitude, longitude, kind, isScreenshot, isFavorite, pixelWidth, pixelHeight, duration,
                                   traits, contentType, caption, keywords, rating, addedDate, metaSignature)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(localIdentifier) DO NOTHING
                """
        ).execute(
            arguments: [
                record.id, record.source, record.contentSignature, record.creationDate?.timeIntervalSince1970, record.modificationDate?.timeIntervalSince1970,
                record.location?.latitude, record.location?.longitude, record.kind.rawValue,
                record.isScreenshot, record.isFavorite, record.pixelWidth, record.pixelHeight, record.duration.seconds,
            ] + Self.metaArguments(record),
        )
        guard db.changesCount > 0 else { return false }
        let rowID = db.lastInsertedRowID
        try insertLocation(record.location, rowID: rowID, db: db)
        if let firstStored {
            try db.cachedStatement(sql: "INSERT INTO photo_first_stored (photoID, at) VALUES (?, ?)").execute(
                arguments: [rowID, firstStored.timeIntervalSince1970],
            )
        }
        return true
    }

    // MARK: Sources

    /// The sources a pass reads, in the order they were added.
    public func sources() throws(IndexError) -> [String] {
        return try read { db in try String.fetchAll(db, sql: "SELECT id FROM source ORDER BY addedAt") }
    }

    public func addSource(_ id: String) throws(IndexError) {
        try write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO source (id, addedAt) VALUES (?, ?)",
                arguments: [id, Date().timeIntervalSince1970],
            )
        }
    }

    /// Forgets a source and every photo, vector and location from it.
    public func removeSource(_ id: String) throws(IndexError) -> Int {
        return try write { db in
            try db.execute(sql: "DELETE FROM source WHERE id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM source_position WHERE source = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM source_listed WHERE source = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM listing_reach WHERE source = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM album WHERE source = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM photo WHERE source = ?", arguments: [id])
            return db.changesCount
        }
    }

    // MARK: Embeddings

    /// Walks pending rows newest first (`creationDate DESC, rowid DESC`, undated last) through the
    /// `photo_creationDate` index with no temp B-tree sort: dated rows first, then undated rows once dated run out.
    static func newestFirst(
        in db: Database,
        from join: String = "photo",
        clauses: [String],
        arguments: StatementArguments,
        after cursor: PendingCursor?,
        limit: Int,
    ) throws -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        guard limit > 0 else { return [] }
        func decode(_ row: Row) -> (rowID: Int64, record: PhotoRecord, cursor: PendingCursor) {
            let rowID: Int64 = row["rowid"]
            let date: Double? = row["creationDate"]
            return (rowID, Self.record(row), PendingCursor(creationDate: date ?? -.infinity, rowID: rowID))
        }
        var results = [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]()
        let inUndated = cursor.map { !$0.creationDate.isFinite } ?? false
        if !inUndated {
            var datedClauses = clauses
            var datedArgs = arguments
            datedClauses.append("photo.creationDate IS NOT NULL")
            if let cursor {
                datedClauses.append("(photo.creationDate, photo.rowid) < (?, ?)")
                _ = datedArgs.append(contentsOf: [cursor.creationDate, cursor.rowID])
            }
            _ = datedArgs.append(contentsOf: [limit])
            let sql = "SELECT photo.* FROM \(join) WHERE \(datedClauses.joined(separator: " AND ")) ORDER BY photo.creationDate DESC, photo.rowid DESC LIMIT ?"
            results = try Row.fetchAll(db, sql: sql, arguments: datedArgs).map(decode)
        }
        let remaining = limit - results.count
        if remaining > 0 {
            var undatedClauses = clauses
            var undatedArgs = arguments
            undatedClauses.append("photo.creationDate IS NULL")
            if let cursor, inUndated {
                undatedClauses.append("photo.rowid < ?")
                _ = undatedArgs.append(contentsOf: [cursor.rowID])
            }
            _ = undatedArgs.append(contentsOf: [remaining])
            let sql = "SELECT photo.* FROM \(join) WHERE \(undatedClauses.joined(separator: " AND ")) ORDER BY photo.rowid DESC LIMIT ?"
            results += try Row.fetchAll(db, sql: sql, arguments: undatedArgs).map(decode)
        }
        return results
    }

    /// Photos of `sources` (every source when nil) without a vector for the current model, newest first, after `cursor`. Walking the
    /// cursor visits each pending photo once per pass, so a photo whose image is not on the Mac yet
    /// stays pending for the next pass instead of being retried in a loop.
    public func pendingEmbeddings(
        from sources: Set<String>?,
        after cursor: PendingCursor?,
        limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        let sourceList = try Self.sourceList(sources)
        let signature = signature
        let join = "photo LEFT JOIN embedding ON embedding.photoID = photo.rowid AND embedding.signature = ?"
        // `+photo.source` keeps SQLite on `photo_creationDate` instead of scanning `photo_source` and sorting.
        let clauses = [
            "embedding.photoID IS NULL",
            "NOT EXISTS (SELECT 1 FROM embedding_failure WHERE photoID = photo.rowid AND signature IN ('', ?))",
            "(? IS NULL OR +photo.source IN (SELECT value FROM json_each(?)))",
        ]
        let arguments: StatementArguments = [signature, signature, sourceList, sourceList]
        return try read { db in
            try Self.newestFirst(in: db, from: join, clauses: clauses, arguments: arguments, after: cursor, limit: limit)
        }
    }

    /// `pendingEmbeddings(from:after:limit:)` among the photos `query`'s SQL filters leave in.
    public func pendingEmbeddings(
        matching query: PhotoQuery, from sources: Set<String>?, after cursor: PendingCursor?, limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        let sourceList = try Self.sourceList(sources)
        let signature = signature
        let join = "photo LEFT JOIN embedding ON embedding.photoID = photo.rowid AND embedding.signature = ?"
        let filters = Self.filters(for: query, preferDateOrder: true)
        let clauses = [
            "embedding.photoID IS NULL",
            "NOT EXISTS (SELECT 1 FROM embedding_failure WHERE photoID = photo.rowid AND signature IN ('', ?))",
            "(? IS NULL OR +photo.source IN (SELECT value FROM json_each(?)))",
        ] + filters.clauses
        var arguments: StatementArguments = [signature, signature, sourceList, sourceList]
        _ = arguments.append(contentsOf: filters.arguments)
        let statementArguments = arguments
        return try read { db in
            try Self.newestFirst(in: db, from: join, clauses: clauses, arguments: statementArguments, after: cursor, limit: limit)
        }
    }

    /// Videos of `sources` (every source when nil) matching `query` (its SQL filters) whose frames are
    /// not indexed yet, newest first.
    public func pendingFrames(
        _ query: PhotoQuery,
        from sources: Set<String>?,
        after cursor: PendingCursor?,
        limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        let sourceList = try Self.sourceList(sources)
        var (clauses, arguments) = Self.filters(for: query, preferDateOrder: true)
        clauses += ["photo.kind = 'video'", "photo.framesIndexed = 0", "(? IS NULL OR +photo.source IN (SELECT value FROM json_each(?)))"]
        _ = arguments.append(contentsOf: [sourceList, sourceList])
        let statementArguments = arguments
        return try read { db in
            try Self.newestFirst(in: db, clauses: clauses, arguments: statementArguments, after: cursor, limit: limit)
        }
    }

    /// Each video's frames and its done mark commit together.
    public func saveFrames(_ videos: [(rowID: Int64, frames: [(time: Double, vector: [Float])])]) throws(IndexError) {
        let signature = signature
        try write { db in
            for video in videos {
                for frame in video.frames {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO video_frame (photoID, signature, time, vector) SELECT ?, ?, ?, ? \(Self.whilePhotoIsHeld)",
                        arguments: [video.rowID, signature, frame.time, VectorCoding.encode(frame.vector), video.rowID],
                    )
                }
                try db.execute(sql: "UPDATE photo SET framesIndexed = 1 WHERE rowid = ?", arguments: [video.rowID])
            }
        }
    }

    /// Neither the Mac nor iCloud gave frames (a slow-motion composition, a broken file). A pass with `IndexOptions.retryFailures` tries again.
    public func markFramesUnreadable(_ rowID: Int64) throws(IndexError) {
        try write { db in try db.execute(sql: "UPDATE photo SET framesIndexed = -1 WHERE rowid = ?", arguments: [rowID]) }
    }

    /// A JSON array of the source ids for `json_each`, or nil for every source.
    private static func sourceList(_ sources: Set<String>?) throws(IndexError) -> String? {
        guard let sources else { return nil }
        guard let list = try? JSONEncoder().encode(sources.sorted()) else { throw .storage("the sources could not be listed") }
        return String(decoding: list, as: UTF8.self)
    }

    public func markUnavailable(_ rowID: Int64) throws(IndexError) {
        try saveEmbeddings([], failures: [(rowID, Self.unavailable)])
    }

    public typealias FrameProgress = PoolIndex.FrameProgress

    public func frameProgress() throws(IndexError) -> FrameProgress {
        return try read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS videos, COALESCE(SUM(framesIndexed = 1), 0) AS indexed, COALESCE(SUM(framesIndexed < 0), 0) AS unreadable
                FROM photo WHERE kind = 'video'
                """)
            let frames = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM video_frame") ?? 0
            return FrameProgress(videos: row?["videos"] ?? 0, indexed: row?["indexed"] ?? 0, unreadable: row?["unreadable"] ?? 0, frames: frames)
        }
    }

    // MARK: Reading

    /// A face pass has read the photo: without one, nobody can say who is in it.
    static let facesRead = "EXISTS (SELECT 1 FROM face_pass WHERE face_pass.photoID = photo.rowid)"

    /// The SQL side of a query's filters: dates, kinds, sources, flags and R*Tree boxes. Exact
    /// circle and polygon tests happen in Swift on what this returns.
    static func filters(for query: PhotoQuery, preferDateOrder: Bool = false) -> (clauses: [String], arguments: StatementArguments) {
        var clauses = [String](), arguments = StatementArguments()
        if let from = query.from {
            clauses.append("photo.creationDate >= ?")
            _ = arguments.append(contentsOf: [from.timeIntervalSince1970])
        }
        if let to = query.to {
            clauses.append("photo.creationDate < ?")
            _ = arguments.append(contentsOf: [to.timeIntervalSince1970])
        }
        if !query.kinds.isEmpty {
            var kindClauses = [String]()
            for kind in query.kinds.sorted(by: { $0.rawValue < $1.rawValue }) {
                if kind == .screenshot {
                    kindClauses.append("photo.isScreenshot = 1")
                } else if kind == .screenRecording {
                    kindClauses.append("(photo.traits & \(PhotoTraits.screenRecording.rawValue)) != 0")
                } else {
                    kindClauses.append("photo.kind = ?")
                    _ = arguments.append(contentsOf: [kind.rawValue])
                }
            }
            clauses.append("(" + kindClauses.joined(separator: " OR ") + ")")
        }
        if !query.sources.isEmpty {
            let column = preferDateOrder ? "+photo.source" : "photo.source"
            clauses.append("\(column) IN (\(databaseQuestionMarks(count: query.sources.count)))")
            _ = arguments.append(contentsOf: StatementArguments(query.sources.sorted()))
        }
        if query.excludeScreenshots { clauses.append("photo.isScreenshot = 0") }
        if !query.traits.isEmpty {
            clauses.append("(photo.traits & ?) != 0")
            _ = arguments.append(contentsOf: [query.traits.rawValue])
        }
        if query.editedOnly { clauses.append("(photo.traits & \(PhotoTraits.edited.rawValue)) != 0") }
        for words in query.words.sorted() where !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            clauses.append("photo.rowid IN (SELECT rowid FROM photo_text WHERE photo_text MATCH ?)")
            _ = arguments.append(contentsOf: [Self.ftsQuery(words)])
        }
        // Names and outlines of `--place` are one group: a photo any of them covers passes.
        var placeGroup = [String]()
        if !query.places.isEmpty {
            let names = Self.placeNameClause(query.places)
            placeGroup.append(names.sql)
            _ = arguments.append(contentsOf: StatementArguments(names.keys))
        }
        let outlineBoxes = query.resolution.placeAreas.flatMap(\.boundingBoxes)
        if !outlineBoxes.isEmpty {
            placeGroup.append(Self.boxClause)
            _ = arguments.append(contentsOf: [Self.boxList(outlineBoxes)])
        }
        if !placeGroup.isEmpty { clauses.append("(" + placeGroup.joined(separator: " OR ") + ")") }
        if !query.events.isEmpty {
            clauses.append("photo.eventID IN (\(databaseQuestionMarks(count: query.events.count)))")
            _ = arguments.append(contentsOf: StatementArguments(query.events.sorted()))
        }
        if !query.albums.isEmpty {
            let marks = databaseQuestionMarks(count: query.albums.count)
            clauses.append("""
                photo.rowid IN (SELECT album_photo.photoID FROM album_photo JOIN album ON album.rowid = album_photo.albumID
                WHERE album.kind NOT IN ('person', 'me') AND (name_key(album.title) IN (\(marks)) OR album.id IN (\(marks))))
                """)
            let names = query.albums.sorted()
            _ = arguments.append(contentsOf: StatementArguments(names.map(\.nameKey)))
            _ = arguments.append(contentsOf: StatementArguments(names))
        }
        // Every named person must be in the photo: "me and Max" means both. With `.any`, the lookup gave one list, theirs together.
        for rows in query.resolution.personRows ?? [] {
            clauses.append("photo.rowid IN (SELECT value FROM json_each(?))")
            _ = arguments.append(contentsOf: ["[" + rows.map(String.init).joined(separator: ",") + "]"])
        }
        // Alone: the photo was read for faces, and every face read in it is one of theirs.
        if query.alone, let faces = query.resolution.personFaces {
            clauses.append(Self.facesRead)
            clauses.append("NOT EXISTS (SELECT 1 FROM face WHERE face.photoID = photo.rowid AND face.rowid NOT IN (SELECT value FROM json_each(?)))")
            _ = arguments.append(contentsOf: ["[" + faces.map(String.init).joined(separator: ",") + "]"])
        }
        // Who a name means is settled by `resolved`: a query that names people without it matches nobody, never everybody.
        let lists = query.people.isEmpty ? 0 : query.peopleMatch == .any ? 1 : query.people.count
        if (query.resolution.personRows?.count ?? 0) != lists { clauses.append("0") }
        if !query.categories.isEmpty {
            clauses.append("photo.rowid IN (SELECT photoID FROM photo_category WHERE inPool AND lower(category) IN (\(databaseQuestionMarks(count: query.categories.count))))")
            _ = arguments.append(contentsOf: StatementArguments(query.categories.map(Self.categoryKey).sorted()))
        }
        if !query.creators.isEmpty {
            clauses.append("lower(photo.creatorBundleID) IN (\(databaseQuestionMarks(count: query.creators.count)))")
            _ = arguments.append(contentsOf: StatementArguments(query.creators.sorted()))
        }
        if let rating = query.minimumRating {
            clauses.append("photo.rating >= ?")
            _ = arguments.append(contentsOf: [rating])
        }
        if let caption = query.caption {
            clauses.append("(photo.caption LIKE ? ESCAPE '\\' OR photo.keywords LIKE ? ESCAPE '\\')")
            // The text is literal: its own % and _ are not wildcards.
            let literal = caption.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
            _ = arguments.append(contentsOf: ["%\(literal)%", "%\(literal)%"])
        }
        if let hasLocation = query.hasLocation {
            clauses.append(hasLocation ? "photo.latitude IS NOT NULL" : "photo.latitude IS NULL")
        }
        if let minimum = query.minimumDuration {
            clauses.append("photo.duration >= ?")
            _ = arguments.append(contentsOf: [minimum.seconds])
        }
        if let maximum = query.maximumDuration {
            clauses.append("photo.duration <= ?")
            _ = arguments.append(contentsOf: [maximum.seconds])
        }
        switch query.orientation {
        case .landscape: clauses.append("photo.pixelWidth > photo.pixelHeight * 1.05")
        case .portrait: clauses.append("photo.pixelHeight > photo.pixelWidth * 1.05")
        case .square: clauses.append("abs(photo.pixelWidth - photo.pixelHeight) <= max(photo.pixelWidth, photo.pixelHeight) * 0.05")
        case nil: break
        }
        if query.favoritesOnly { clauses.append("photo.isFavorite = 1") }
        let boxes = query.areas.flatMap(\.boundingBoxes) + query.boxes
        if !boxes.isEmpty {
            clauses.append(Self.boxClause)
            _ = arguments.append(contentsOf: [Self.boxList(boxes)])
        }
        return (clauses, arguments)
    }

    /// Photos filed under any of the names; "Town, Region, Country" needs one place going by every part.
    static func placeNameClause(_ places: Set<String>) -> (sql: String, keys: [String]) {
        var alternatives = [String](), keys = [String]()
        for name in places.sorted() {
            let parts = placeKeys(name)
            alternatives.append("photo.placeID IN (" + parts.map { _ in "SELECT placeID FROM place_name WHERE key = ?" }.joined(separator: " INTERSECT ") + ")")
            keys += parts
        }
        return ("(" + alternatives.joined(separator: " OR ") + ")", keys)
    }

    /// The R*Tree prefilter for the boxes `boxList` binds as one value: a join, not an `OR` per box, so an
    /// outline of thousands of parts stays inside SQLite's limits on an expression. `CROSS JOIN` keeps the
    /// boxes outside, so each one is an R*Tree search; the planner otherwise scans the whole tree per box.
    private static let boxClause = """
        photo.rowid IN (SELECT photo_location.id FROM json_each(?) AS box CROSS JOIN photo_location
        WHERE photo_location.minLatitude <= json_extract(box.value, '$[0]') AND photo_location.maxLatitude >= json_extract(box.value, '$[1]')
          AND photo_location.minLongitude <= json_extract(box.value, '$[2]') AND photo_location.maxLongitude >= json_extract(box.value, '$[3]'))
        """

    /// Each box as [max latitude, min latitude, max longitude, min longitude], in one JSON array.
    private static func boxList(_ boxes: [BoundingBox]) -> String {
        "[" + boxes.map { "[\($0.maxLatitude),\($0.minLatitude),\($0.maxLongitude),\($0.minLongitude)]" }.joined(separator: ",") + "]"
    }

    /// Where and when each located photo that passes `query`'s SQL filters was taken, newest first, undated last:
    /// the id, the source, the coordinate and the date alone, so a library of tens of thousands reads in milliseconds.
    public func locations(_ query: PhotoQuery) throws(IndexError) -> [PhotoLocation] {
        var (clauses, arguments) = Self.filters(for: query, preferDateOrder: true)
        clauses.append("photo.latitude IS NOT NULL")
        let sql = """
            SELECT photo.localIdentifier, photo.source, photo.latitude, photo.longitude, photo.creationDate FROM photo
            WHERE \(clauses.joined(separator: " AND ")) ORDER BY photo.creationDate DESC, photo.rowid DESC
            """
        let statementArguments = arguments
        return try read { db in
            var located = [PhotoLocation]()
            let rows = try Row.fetchCursor(db, sql: sql, arguments: statementArguments)
            while let row = try rows.next() {
                located.append(PhotoLocation(
                    id: row[0], source: row[1], coordinate: Coordinate(latitude: row[2], longitude: row[3]),
                    date: (row[4] as Double?).map(Date.init(timeIntervalSince1970:))))
            }
            return located
        }
    }

    /// Streams the photos that pass the metadata and R*Tree filters, one row at a time, so memory
    /// stays flat however large the library is. `vector` is the stored half-float vector when
    /// asked for; it is only valid inside the call.
    public func scan(
        _ query: PhotoQuery,
        withVectors: Bool,
        _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>?) throws -> Void,
    ) throws(IndexError) {
        var (clauses, arguments) = Self.filters(for: query)
        var sql = withVectors
            ? "SELECT photo.*, embedding.vector FROM photo JOIN embedding ON embedding.photoID = photo.rowid AND embedding.signature = ?"
            : "SELECT photo.* FROM photo"
        if withVectors { arguments = [signature] + arguments }
        if !clauses.isEmpty { sql += " WHERE " + clauses.joined(separator: " AND ") }
        let statementArguments = arguments
        try read { db in
            let rows = try Row.fetchCursor(db, sql: sql, arguments: statementArguments)
            while let row = try rows.next() {
                let record = Self.record(row)
                if withVectors {
                    try row.withUnsafeData(named: "vector") { data in
                        guard let data else { return try visit(record, nil) }
                        try data.withUnsafeBytes { raw in try visit(record, raw.bindMemory(to: Float16.self)) }
                    }
                } else {
                    try visit(record, nil)
                }
            }
        }
    }

    /// Streams the dated photos that pass the filters with their vectors, oldest first, on the date index unless an
    /// album, event, place, area, person, category or word filter leads: then the photos it matches are sorted.
    /// `CROSS JOIN` keeps the photos leading: led by the vectors, SQLite sorts them all in a temporary file as large as they are.
    public func scanOldestFirst(_ query: PhotoQuery, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>) throws -> Void) throws(IndexError) {
        let (clauses, filterArguments) = Self.filters(for: query, preferDateOrder: true)
        let sql = """
            SELECT photo.*, embedding.vector FROM photo CROSS JOIN embedding ON embedding.photoID = photo.rowid AND embedding.signature = ?
            WHERE \((["photo.creationDate IS NOT NULL"] + clauses).joined(separator: " AND "))
            ORDER BY photo.creationDate, photo.rowid
            """
        let arguments: StatementArguments = [signature] + filterArguments
        try read { db in
            let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
            while let row = try rows.next() {
                let record = Self.record(row)
                try row.withUnsafeData(named: "vector") { data in
                    guard let data else { return }
                    try data.withUnsafeBytes { raw in try visit(record, raw.bindMemory(to: Float16.self)) }
                }
            }
        }
    }

    /// The scoring pass of a search: only the id, location and vector of each photo that passes
    /// the filters. Decoding every column of 49,000 rows cost more than scoring them; the few
    /// results are read in full afterwards with `records(ids:)`.
    public func scanVectors(
        _ query: PhotoQuery,
        _ visit: (_ id: String, _ location: Coordinate?, _ vector: UnsafeBufferPointer<Float16>) throws -> Void,
    ) throws(IndexError) {
        var (clauses, arguments) = Self.filters(for: query)
        var sql = """
            SELECT photo.localIdentifier, photo.latitude, photo.longitude, embedding.vector
            FROM photo JOIN embedding ON embedding.photoID = photo.rowid AND embedding.signature = ?
            """
        arguments = [signature] + arguments
        if !clauses.isEmpty { sql += " WHERE " + clauses.joined(separator: " AND ") }
        let statementArguments = arguments
        try read { db in
            let rows = try Row.fetchCursor(db, sql: sql, arguments: statementArguments)
            while let row = try rows.next() {
                let latitude: Double? = row[1], longitude: Double? = row[2]
                let location = latitude.flatMap { lat in longitude.map { Coordinate(latitude: lat, longitude: $0) } }
                try row.withUnsafeData(atIndex: 3) { data in
                    guard let data else { return }
                    try data.withUnsafeBytes { raw in try visit(row[0], location, raw.bindMemory(to: Float16.self)) }
                }
            }
        }
    }

    /// The newest stills, with or without a vector, for a benchmark.
    public func newestStills(limit: Int) throws(IndexError) -> [PhotoRecord] {
        return try read { db in
            try Row.fetchAll(
                db, sql: """
                    SELECT * FROM photo WHERE kind != 'video'
                      AND NOT EXISTS (SELECT 1 FROM embedding_failure WHERE photoID = photo.rowid AND signature = '')
                    ORDER BY creationDate DESC LIMIT ?
                    """,
                arguments: [limit]).map(Self.record)
        }
    }

    public func vector(for id: String) throws(IndexError) -> [Float]? {
        let signature = signature
        return try read { db in
            let data = try Data.fetchOne(db, sql: """
                SELECT embedding.vector FROM embedding JOIN photo ON photo.rowid = embedding.photoID
                WHERE photo.localIdentifier = ? AND embedding.signature = ?
                """, arguments: [id, signature])
            return data.map(VectorCoding.decode)
        }
    }

    /// A spread of videos across the library, for a benchmark of video frames.
    public func videoRecords(limit: Int) throws(IndexError) -> [PhotoRecord] {
        return try read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM photo WHERE kind = 'video' ORDER BY (rowid * 2654435761) % 1000003 LIMIT ?", arguments: [limit])
                .map(Self.record)
        }
    }

    /// The newest photos that already have a vector, so their thumbnails are known to load.
    func records(limit: Int) throws(IndexError) -> [PhotoRecord] {
        let signature = signature
        return try read { db in
            try Row.fetchAll(db, sql: """
                SELECT photo.* FROM photo JOIN embedding ON embedding.photoID = photo.rowid AND embedding.signature = ?
                ORDER BY photo.creationDate DESC LIMIT ?
                """, arguments: [signature, limit]).map(Self.record)
        }
    }

    public func records(ids: [String]) throws(IndexError) -> [PhotoRecord] {
        return try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM photo WHERE localIdentifier IN (\(databaseQuestionMarks(count: ids.count)))",
                arguments: StatementArguments(ids),
            )
            let byID = Dictionary(rows.map(Self.record).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return ids.compactMap { byID[$0] }
        }
    }

    static func record(_ row: Row) -> PhotoRecord {
        let latitude: Double? = row["latitude"], longitude: Double? = row["longitude"]
        return PhotoRecord(
            id: row["localIdentifier"],
            source: row["source"],
            contentSignature: row["contentSignature"],
            creationDate: (row["creationDate"] as Double?).map(Date.init(timeIntervalSince1970:)),
            modificationDate: (row["modificationDate"] as Double?).map(Date.init(timeIntervalSince1970:)),
            location: latitude.flatMap { lat in longitude.map { Coordinate(latitude: lat, longitude: $0) } },
            kind: PhotoQuery.Kind(rawValue: row["kind"]) ?? .photo,
            isScreenshot: row["isScreenshot"],
            isFavorite: row["isFavorite"],
            pixelWidth: row["pixelWidth"],
            pixelHeight: row["pixelHeight"],
            duration: Duration(seconds: row["duration"]) ?? .zero,
            traits: PhotoTraits(rawValue: row["traits"] ?? 0),
            creator: row["creatorBundleID"],
            event: row["eventID"],
            place: row["placeName"],
            contentType: row["contentType"],
            caption: row["caption"],
            keywords: (row["keywords"] as String?)?.split(separator: "\n").map(String.init) ?? [],
            rating: row["rating"],
            addedDate: (row["addedDate"] as Double?).map(Date.init(timeIntervalSince1970:)),
        )
    }
}

extension PhotoStore: IndexStore, PeopleIndex, LibraryIndex { }

/// Vectors on disk are little-endian half floats: 1.5 KB per photo for SigLIP's 768 dimensions.
enum VectorCoding {
    static func encode(_ vector: [Float]) -> Data {
        vector.map { Float16($0) }.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func decode(_ data: Data) -> [Float] {
        data.withUnsafeBytes { raw in raw.bindMemory(to: Float16.self).map(Float.init) }
    }
}

/// Reads what a SQLite file records without creating anything beside it.
enum SQLiteFile {
    /// Where GRDB records the migrations it ran.
    static let migrationsTable = "grdb_migrations"

    /// SQLite's own message, such as "file is not a database".
    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Whether `url`, after its links, is a regular file. Opening anything else can block: a named
    /// pipe waits for a writer.
    static func isRegularFile(_ url: URL) -> Bool {
        let type = (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[.type] as? FileAttributeType
        return type == .typeRegular
    }

    /// The migrations a file records and its tables, read without creating anything beside it:
    /// - `-wal` and `-shm`: a read-only open, which reads the `-wal` and adds nothing;
    /// - no `-shm` and no `-wal`, or an empty one: an immutable open, which reads the file alone and
    ///   makes nothing (only then: closing an immutable handle drops this process's locks on a file
    ///   another connection of it holds, and a `-shm` means one may);
    /// - otherwise (a restored backup with a `-wal` but no `-shm`, say): a read-only open there would
    ///   make the missing file, or fail in a folder it cannot write, and an immutable one would miss
    ///   what only the `-wal` holds, so the files are cloned into a private folder and read there.
    static func recorded(at url: URL) throws(Failure) -> (migrations: [String], tables: Set<String>) {
        let manager = FileManager.default
        // SQLite follows a link to the file and keeps the companions beside it, so look there.
        let url = url.resolvingSymlinksInPath()
        guard isRegularFile(url) else { throw Failure(message: "\(url.path) is not a regular file") }
        let wal = URL(filePath: url.path + "-wal"), shm = URL(filePath: url.path + "-shm")
        let walBytes = (try? manager.attributesOfItem(atPath: wal.path))?[.size] as? Int
        let hasShm = manager.fileExists(atPath: shm.path)
        if walBytes != nil, hasShm { return try read(url.path, at: url) }
        if !hasShm, (walBytes ?? 0) == 0 { return try read(url.absoluteString + "?immutable=1", at: url) }
        // A new folder on the index's own volume, so the copies are clones; it is ours to remove.
        let folder = (try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true))
            ?? manager.temporaryDirectory.appending(path: "pool-index-check-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: folder) }
        let copy = folder.appending(path: url.lastPathComponent)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try manager.copyItem(at: url, to: copy)
            if walBytes != nil { try manager.copyItem(at: wal, to: URL(filePath: copy.path + "-wal")) }
        } catch {
            throw Failure(message: "\(url.path) could not be read apart from its missing companion file: \(error.localizedDescription)")
        }
        // The copy is private, so it may be opened for writing: SQLite then makes what it lacks there.
        return try read(copy.path, at: url, mode: SQLITE_OPEN_READWRITE)
    }

    private static func read(_ name: String, at url: URL, mode: Int32 = SQLITE_OPEN_READONLY) throws(Failure) -> (migrations: [String], tables: Set<String>) {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(name, &db, mode | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            throw Failure(message: "SQLite could not open \(url.path): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory")")
        }
        // As long as a store's open waits for another writer.
        sqlite3_busy_timeout(db, 2_000)
        let tables = Set(try strings(db, "SELECT name FROM sqlite_master WHERE type = 'table'"))
        guard tables.contains(migrationsTable) else { return ([], tables) }
        return (try strings(db, "SELECT identifier FROM \(migrationsTable)"), tables)
    }

    private static func strings(_ db: OpaquePointer?, _ sql: String) throws(Failure) -> [String] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let failure = { Failure(message: "SQLite error: \(String(cString: sqlite3_errmsg(db)))") }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        var values = [String]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: values.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
            case SQLITE_DONE: return values
            default: throw failure()
            }
        }
    }
}

/// The latch `stopWriting()` sets, read by SQLite's progress handler on every connection of the store.
extension PhotoStore {
    /// Stops a store while it opens, before there is a store to stop: the open ends at once, and what it was
    /// making or migrating rolls back. The store it opens shares the stop, as `stopWriting()`.
    package final class Opening: Sendable {
        let stopping = Stopping()

        package init() {}

        package func stop() { stopping.set() }
    }

    /// The stop of the stores opened in its scope.
    @TaskLocal package static var opening: Opening?
}

final class Stopping: Sendable {
    private let flag = Atomic(false)
    private let opening = Atomic(true)
    private let hurried = Atomic(false)

    var isSet: Bool { flag.load(ordering: .acquiring) }
    var isOpening: Bool { opening.load(ordering: .acquiring) }
    var isHurried: Bool { hurried.load(ordering: .acquiring) }

    func set() { flag.store(true, ordering: .releasing) }
    func opened() { opening.store(false, ordering: .releasing) }
    func hurry(_ on: Bool) { hurried.store(on, ordering: .releasing) }

    /// SQLite asks every 1,000 instructions; a non-zero answer interrupts the statement.
    func watch(_ connection: OpaquePointer?) {
        sqlite3_progress_handler(connection, 1_000, { context in
            guard let context else { return 0 }
            return Unmanaged<Stopping>.fromOpaque(context).takeUnretainedValue().isSet ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }
}
