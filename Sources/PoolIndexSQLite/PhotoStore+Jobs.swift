import Foundation
internal import GRDB
@_spi(PoolCLI) public import PoolCategories
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) public import PoolPlaces
@_spi(PoolCLI) public import PoolSearch
public import PoolSources

extension PhotoStore {
    // MARK: Descriptions

    /// Photos and screenshots the query covers that `describer` has not described, with any text
    /// the text job found, by row.
    public func pendingDescriptions(_ query: PhotoQuery, describer: String, after rowID: Int64, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, text: String?)] {
        var (clauses, arguments) = Self.filters(for: query)
        clauses += [
            "photo.kind != 'video'", "photo.rowid > ?",
            "NOT EXISTS (SELECT 1 FROM photo_description WHERE photo_description.photoID = photo.rowid AND describer = ?)",
        ]
        _ = arguments.append(contentsOf: [rowID, describer, limit])
        let sql = """
            SELECT photo.*, photo_text.text AS readText FROM photo LEFT JOIN photo_text ON photo_text.rowid = photo.rowid
            WHERE \(clauses.joined(separator: " AND ")) ORDER BY photo.rowid LIMIT ?
            """
        let statementArguments = arguments
        return try read { db in
            try Row.fetchAll(db, sql: sql, arguments: statementArguments).map { ($0["rowid"], Self.record($0), $0["readText"]) }
        }
    }

    public func saveDescriptions(_ results: [(rowID: Int64, text: String)], describer: String) throws(IndexError) {
        try write { db in
            for (rowID, text) in results {
                // A delete, not INSERT OR REPLACE: a replace skips the delete trigger that keeps the FTS index in step.
                try db.execute(sql: "DELETE FROM photo_description WHERE photoID = ? AND describer = ?", arguments: [rowID, describer])
                try db.execute(
                    sql: "INSERT INTO photo_description (photoID, describer, text) SELECT ?, ?, ? \(Self.whilePhotoIsHeld)",
                    arguments: [rowID, describer, text, rowID],
                )
            }
        }
    }

    /// Photo ids whose words hold most of the texts' telling words, best first (BM25). A photo's
    /// words are the text read from it and its descriptions together.
    public func wordRanks(for texts: [String], limit: Int) throws(IndexError) -> [String: Int] {
        let words = Set(Self.terms(of: texts))
        guard !words.isEmpty else { return [:] }
        let ids = try read { db in
            let total = try Self.photosWithWords(db)
            // BM25 adds up over words and a photo's texts: one pass per word gives its holders and scores (lower is better).
            var scores = [Int64: Double](), held = [Int64: Double](), all = 0.0
            for word in words.sorted().map({ "\"\($0)\"" }) {
                var holding = [Int64: Double]()
                for row in try Row.fetchAll(db, sql: """
                    SELECT rowid AS photoID, bm25(photo_text) AS rank FROM photo_text WHERE photo_text MATCH ?
                    UNION ALL
                    SELECT photo_description.photoID, bm25(photo_description_fts) FROM photo_description_fts
                    JOIN photo_description ON photo_description.rowid = photo_description_fts.rowid WHERE photo_description_fts MATCH ?
                    """, arguments: [word, word]) {
                    holding[row["photoID"], default: 0] += row["rank"] as Double
                }
                guard Self.isTelling(holders: holding.count, of: total) else { continue }
                let rarity = log(Double(total) / Double(holding.count))
                all += rarity
                for (id, score) in holding {
                    scores[id, default: 0] += score
                    held[id, default: 0] += rarity
                }
            }
            scores = scores.filter { (held[$0.key] ?? 0) >= all * Self.tellingShare - 1e-9 }
            let best = scores.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.prefix(limit).map(\.key)
            guard !best.isEmpty else { return [String]() }
            let names = Dictionary(uniqueKeysWithValues: try Row.fetchAll(
                db, sql: "SELECT rowid, localIdentifier FROM photo WHERE rowid IN (\(databaseQuestionMarks(count: best.count)))",
                arguments: StatementArguments(best)).map { ($0["rowid"] as Int64, $0["localIdentifier"] as String) })
            return best.compactMap { names[$0] }
        }
        var ranks = [String: Int]()
        for id in ids where ranks[id] == nil { ranks[id] = ranks.count + 1 }
        return ranks
    }

    /// The words of search texts, as FTS5 takes them: runs of letters and digits, in the order asked.
    static func terms(of texts: [String]) -> [String] {
        texts.flatMap { $0.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) }.map { $0.lowercased() }
    }

    /// Photos with words: text read from them, or a description that says something.
    static func photosWithWords(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM (SELECT rowid FROM photo_text UNION SELECT photoID FROM photo_description WHERE text != '')
            """) ?? 0
    }

    /// A word most photos hold tells none apart, and one that none holds finds nothing.
    static func isTelling(holders: Int, of total: Int) -> Bool { holders > 0 && holders * 2 <= total }

    /// Of the texts' telling words, the ones the text read from each of `ids` holds, in the order asked.
    public func wordsFound(of texts: [String], in ids: [String]) throws(IndexError) -> [String: [String]] {
        var seen = Set<String>()
        let words = Self.terms(of: texts).filter { seen.insert($0).inserted }
        guard !words.isEmpty, !ids.isEmpty else { return [:] }
        return try read { db in
            let total = try Self.photosWithWords(db)
            let telling = try words.map { "\"\($0)\"" }.filter { word in
                let holders = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM (
                        SELECT rowid FROM photo_text WHERE photo_text MATCH ?
                        UNION
                        SELECT photo_description.photoID FROM photo_description_fts
                        JOIN photo_description ON photo_description.rowid = photo_description_fts.rowid WHERE photo_description_fts MATCH ?)
                    """, arguments: [word, word]) ?? 0
                return Self.isTelling(holders: holders, of: total)
            }
            guard !telling.isEmpty else { return [:] }
            var found = [String: [String]]()
            for row in try Row.fetchAll(db, sql: """
                SELECT photo.localIdentifier AS id, photo.rowid AS rowID FROM photo JOIN photo_text ON photo_text.rowid = photo.rowid
                WHERE photo.localIdentifier IN (\(databaseQuestionMarks(count: ids.count)))
                """, arguments: StatementArguments(ids)) {
                // One row each: a MATCH alone would walk every photo whose text holds a common word.
                let held = try telling.filter { word in
                    try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM photo_text WHERE photo_text MATCH ? AND rowid = ?)", arguments: [word, row["rowID"] as Int64]) == true
                }
                if !held.isEmpty { found[row["id"]] = held.map { String($0.dropFirst().dropLast()) } }
            }
            return found
        }
    }

    /// How much of a search's telling words, weighted by rarity, a photo's words must hold. Every
    /// word finds nothing for everyday wording; any word lets a common one outvote the image
    /// ranking, as measured.
    static let tellingShare = 2.0 / 3

    /// Which of `ids` have words: text read from the photo, or a description that says something.
    public func withWords(among ids: [String]) throws(IndexError) -> Set<String> {
        return try read { db in
            try Set(String.fetchAll(db, sql: """
                SELECT localIdentifier FROM photo
                WHERE localIdentifier IN (\(databaseQuestionMarks(count: ids.count)))
                AND (EXISTS (SELECT 1 FROM photo_text WHERE photo_text.rowid = photo.rowid)
                    OR EXISTS (SELECT 1 FROM photo_description WHERE photoID = photo.rowid AND text != ''))
                """, arguments: StatementArguments(ids)))
        }
    }

    public func descriptionCount() throws(IndexError) -> Int {
        return try read { db in try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT photoID) FROM photo_description") ?? 0 }
    }

    /// A listing that counts photos in SQL, with the condition that makes a photo one of its own:
    /// the listing and the coverage reported beside it read the same one.
    public enum Listing: Sendable {
        case events, places

        var holds: String {
            switch self {
            case .events: "photo.eventID IS NOT NULL"
            case .places: "photo.placeID > 0"
            }
        }
    }

    /// For each filter in `query` that reads what an opt-in job writes, how far that job has got
    /// among the photos the query's other filters leave. Another such filter rules a photo out only
    /// once its own job has read it, or never can: a photo neither job has read is one this job has
    /// not covered. For a `listing` the count is among its own photos and by the exact region, as
    /// the listing counts; a search's is by the region's box, since a search keeps no list of ids.
    public func filterCoverage(for query: PhotoQuery, listing: Listing?) throws(IndexError) -> [FilterCoverage] {
        // `only` holds the filter by itself; nil for one that ranks and leaves nothing out.
        var jobs = [(filter: FilterCoverage.Filter, only: PhotoQuery?, covered: String, applies: String)]()
        var rest = query
        let stills = "photo.kind != 'video'"
        if !query.words.isEmpty {
            var only = PhotoQuery()
            only.words = query.words
            rest.words = []
            jobs.append((.words, only, "photo.textRead = 1", stills))
        }
        if !query.creators.isEmpty {
            var only = PhotoQuery()
            only.creators = query.creators
            rest.creators = []
            // 2 is read for good; 1 only means the original was not on this Mac. Only Photos records a creator.
            jobs.append((.creator, only, "photo.creatorChecked = 2", "\(stills) AND photo.source = '\(creatorSource)'"))
        }
        if query.hybrid {
            jobs.append((.hybrid, nil, "photo.textRead = 1", stills))
        }
        if query.alone {
            var only = PhotoQuery()
            (only.alone, only.people, only.peopleMatch, only.resolution.personRows, only.resolution.personFaces) = (true, query.people, query.peopleMatch, query.resolution.personRows, query.resolution.personFaces)
            rest.alone = false
            jobs.append((.alone, only, Self.facesRead, stills))
        }
        guard !jobs.isEmpty else { return [] }
        var (shared, sharedArguments) = Self.filters(for: rest)
        if let listing {
            try narrowToExactRegion(rest, &shared, &sharedArguments)
            shared.append(listing.holds)
        }
        return try read { db in
            try jobs.compactMap { job in
                if let only = job.only, Self.filters(for: only).clauses.isEmpty { return nil }
                var (clauses, arguments) = (shared, sharedArguments)
                for other in jobs where other.filter != job.filter {
                    // A filter that names nothing (a blank word) leaves nothing out.
                    guard let only = other.only, case let (theirs, values) = Self.filters(for: only), !theirs.isEmpty else { continue }
                    clauses.append("((\(other.applies) AND NOT (\(other.covered))) OR (\(theirs.joined(separator: " AND "))))")
                    _ = arguments.append(contentsOf: values)
                }
                let scope = (clauses + [job.applies]).joined(separator: " AND ")
                let of = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo WHERE \(scope)", arguments: arguments) ?? 0
                let covered = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo WHERE \(scope) AND \(job.covered)", arguments: arguments) ?? 0
                return covered < of ? FilterCoverage(filter: job.filter, covered: covered, of: of) : nil
            }
        }
    }

    public func filterCoverage(for query: PhotoQuery) throws(IndexError) -> [FilterCoverage] {
        try filterCoverage(for: query, listing: nil)
    }

    /// What else the index holds about a photo, for its detail.
    public typealias Membership = PoolIndex.Membership

    /// `people` are everyone the index knows, as the people code worked them out.
    public func membership(ids: [String], people: [PersonPhotos]) throws(IndexError) -> [String: Membership] {
        var peopleByRow = [Int64: [PersonRef]]()
        for person in people {
            for row in person.photoRows { peopleByRow[row, default: []].append(person.person) }
        }
        return try read { db in
            var result = [String: Membership]()
            for id in ids {
                guard let rowID = try Int64.fetchOne(db, sql: "SELECT rowid FROM photo WHERE localIdentifier = ?", arguments: [id]) else { continue }
                var entry = Membership()
                for row in try Row.fetchAll(db, sql: """
                    SELECT album.title, album.kind FROM album JOIN album_photo ON album_photo.albumID = album.rowid
                    WHERE album_photo.photoID = ? ORDER BY album.title
                    """, arguments: [rowID]) {
                    let kind: String = row["kind"]
                    if kind != "person", kind != "me" { entry.albums.append(row["title"]) }
                }
                entry.people = (peopleByRow[rowID] ?? []).sorted { ($0.name, $0.id) < ($1.name, $1.id) }
                entry.category = try String.fetchOne(db, sql: "SELECT category FROM photo_category WHERE photoID = ? AND inPool", arguments: [rowID])
                entry.hasText = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM photo_text WHERE rowid = ?)", arguments: [rowID]) == true
                entry.described = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM photo_description WHERE photoID = ?)", arguments: [rowID]) == true
                result[id] = entry
            }
            return result
        }
    }

    public typealias Evidence = PoolIndex.PhotoEvidence

    /// Each photo's category, whether text was read in it, and with `words`, the piece of its read text
    /// that holds any of them: indexed reads for a page of results, no model.
    public func evidence(ids: [String], words: [String] = []) throws(IndexError) -> [String: Evidence] {
        guard !ids.isEmpty else { return [:] }
        let terms = Set(words.flatMap { $0.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) }.map { $0.lowercased() })
        let match = terms.sorted().map { "\"\($0)\"" }.joined(separator: " OR ")
        return try read { db in
            var result = [String: Evidence]()
            var withText = [(id: String, rowID: Int64)]()
            for row in try Row.fetchAll(db, sql: """
                SELECT photo.localIdentifier AS id, photo.rowid AS rowID,
                    (SELECT category FROM photo_category WHERE photoID = photo.rowid AND inPool) AS category,
                    photo.textRead, EXISTS (SELECT 1 FROM photo_text WHERE photo_text.rowid = photo.rowid) AS hasText
                FROM photo WHERE localIdentifier IN (\(databaseQuestionMarks(count: ids.count)))
                """, arguments: StatementArguments(ids)) {
                let hasText: Bool = row["hasText"]
                result[row["id"]] = Evidence(category: row["category"], hasText: row["textRead"] ? hasText : nil)
                if hasText { withText.append((row["id"], row["rowID"])) }
            }
            guard !match.isEmpty else { return result }
            // One row each: a MATCH alone would walk every photo whose text holds a common word.
            for (id, rowID) in withText {
                guard let piece = try String.fetchOne(db, sql: """
                    SELECT snippet(photo_text, 0, '', '', '…', 12) FROM photo_text WHERE photo_text MATCH ? AND rowid = ?
                    """, arguments: [match, rowID]) else { continue }
                result[id]?.textMatch = piece.split(whereSeparator: \.isNewline).joined(separator: " ")
            }
            return result
        }
    }

    // MARK: Categories

    /// "Twitter post", "twitter-post" and "twitter_post" all name the head's `twitter_post`.
    static func categoryKey(_ name: String) -> String {
        name.lowercased().split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" }).joined(separator: "_")
    }

    /// Photos with a vector of this store's model and no category of `version` yet. The screenshot head is
    /// trained on screenshots (on camera photos it calls most places "Location"), so without a head
    /// for other photos only screenshots are pending.
    public func pendingCategories(version: String, screenshotsOnly: Bool, after rowID: Int64, limit: Int) throws(IndexError) -> [(rowID: Int64, isScreenshot: Bool, vector: [Float])] {
        return try read { db in
            // `+signature` keeps SQLite on the (photoID, signature) key: through the signature index each page read and sorted every vector.
            try Row.fetchAll(db, sql: """
                SELECT embedding.photoID, photo.isScreenshot, embedding.vector FROM embedding
                JOIN photo ON photo.rowid = embedding.photoID AND (photo.isScreenshot OR NOT ?)
                LEFT JOIN photo_category ON photo_category.photoID = embedding.photoID AND photo_category.version = ?
                WHERE embedding.photoID > ? AND +embedding.signature = ? AND photo_category.photoID IS NULL
                ORDER BY embedding.photoID LIMIT ?
                """, arguments: [screenshotsOnly, version, rowID, signature, limit]).map { row in
                    (row["photoID"], row["isScreenshot"], VectorCoding.decode(row["vector"]))
                }
        }
    }

    public typealias CategoryLabel = PoolCategories.CategoryLabel

    public func saveCategories(_ labels: [(rowID: Int64, label: CategoryLabel)], version: String) throws(IndexError) {
        try write { db in
            for (rowID, label) in labels {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO photo_category (photoID, version, category, inPool, confidence, margin, zeroShotCategory)
                    SELECT ?, ?, ?, ?, ?, ?, ? \(Self.whilePhotoIsHeld)
                    """, arguments: [rowID, version, label.category, label.inPool, label.confidence, label.margin, label.zeroShotCategory, rowID])
            }
        }
    }

    public func categories(of ids: [String]) throws(IndexError) -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        return try read { db in
            var found = [String: String]()
            for row in try Row.fetchAll(db, sql: """
                SELECT photo.localIdentifier AS id, photo_category.category FROM photo
                JOIN photo_category ON photo_category.photoID = photo.rowid AND photo_category.inPool
                WHERE photo.localIdentifier IN (\(databaseQuestionMarks(count: ids.count)))
                """, arguments: StatementArguments(ids)) {
                found[row["id"]] = row["category"]
            }
            return found
        }
    }

    public typealias CategorySummary = PoolCategories.CategorySummary

    /// Auto albums with at least `minimumSize` photos, largest first; five by default.
    public func categories(minimumSize: Int = 5) throws(IndexError) -> [CategorySummary] {
        return try read { db in
            try Row.fetchAll(db, sql: """
                SELECT category, COUNT(*) AS count, MAX(photo.creationDate) AS newest
                FROM photo_category JOIN photo ON photo.rowid = photo_category.photoID
                WHERE inPool GROUP BY category HAVING COUNT(*) >= ? ORDER BY count DESC
                """, arguments: [minimumSize]).map { row in
                    CategorySummary(category: row["category"], count: row["count"], newest: (row["newest"] as Double?).map(Date.init(timeIntervalSince1970:)))
                }
        }
    }

    /// Drops models' vectors and failures in one transaction, for removing a model or replacing its
    /// files, so new files try every photo again. Failures under the empty signature stay.
    public func deleteVectors(signatures: [String]) throws(IndexError) {
        try write { db in
            for signature in signatures where !signature.isEmpty {
                try db.execute(sql: "DELETE FROM embedding WHERE signature = ?", arguments: [signature])
                try db.execute(sql: "DELETE FROM video_frame WHERE signature = ?", arguments: [signature])
                try db.execute(sql: "DELETE FROM embedding_failure WHERE signature = ?", arguments: [signature])
            }
        }
    }

    // MARK: Places

    public func queryNames() throws(IndexError) -> QueryNames {
        try read { db in
            let placed = "SELECT DISTINCT placeID FROM photo WHERE placeID > 0"
            var keys = [Int64: Set<String>]()
            for row in try Row.fetchAll(db, sql: "SELECT placeID, key FROM place_name WHERE placeID IN (\(placed))") {
                keys[row["placeID"], default: []].insert(row["key"])
            }
            let places = try Row.fetchAll(db, sql: "SELECT id, name, region, country, latitude, longitude FROM place WHERE id IN (\(placed)) ORDER BY id").map { row in
                QueryNames.Place(
                    name: row["name"], region: row["region"], country: row["country"],
                    coordinate: Coordinate(latitude: row["latitude"], longitude: row["longitude"]), keys: keys[row["id"]] ?? [])
            }
            return QueryNames(
                places: places,
                unplacedPhotos: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo WHERE latitude IS NOT NULL AND placeID IS NULL") ?? 0,
                categories: Set(try String.fetchAll(db, sql: "SELECT DISTINCT category FROM photo_category WHERE inPool")),
                unreadTextPhotos: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo WHERE kind != 'video' AND textRead = 0") ?? 0)
        }
    }

    /// Located photos without a place yet.
    public func unplacedPhotos() throws(IndexError) -> [(rowID: Int64, location: Coordinate)] {
        return try read { db in
            try Row.fetchAll(db, sql: "SELECT rowid, latitude, longitude FROM photo WHERE latitude IS NOT NULL AND placeID IS NULL").map { row in
                (row["rowid"], Coordinate(latitude: row["latitude"], longitude: row["longitude"]))
            }
        }
    }

    /// Stores each photo's place, with every name it, its region and its country go by. A photo
    /// near no place gets 0, so it is not looked up again until its location changes.
    public func savePlaces(_ assignments: [(rowID: Int64, place: Places.Place?)]) throws(IndexError) {
        try write { db in
            var saved = Set<Int64>()
            var countryNames = [String: Set<String>]()
            for (rowID, place) in assignments {
                guard let place else {
                    try db.execute(sql: "UPDATE photo SET placeID = 0, placeName = NULL WHERE rowid = ?", arguments: [rowID])
                    continue
                }
                if saved.insert(place.id).inserted {
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO place (id, name, region, country, countryCode, population, latitude, longitude)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [
                            place.id, place.name, place.region, place.country, place.countryCode, place.population,
                            place.coordinate.latitude, place.coordinate.longitude,
                        ])
                    let country = countryNames[place.countryCode] ?? Places.countryNames(place.countryCode)
                    countryNames[place.countryCode] = country
                    let names = Set((place.names + country + [place.region, place.country, place.countryCode].compactMap(\.self)).map(Places.key)).subtracting([""])
                    for key in names {
                        try db.execute(sql: "INSERT OR IGNORE INTO place_name (key, placeID) VALUES (?, ?)", arguments: [key, place.id])
                    }
                }
                try db.execute(sql: "UPDATE photo SET placeID = ?, placeName = ? WHERE rowid = ?", arguments: [place.id, place.label, rowID])
            }
        }
    }

    public typealias PlaceSummary = PoolPlaces.PlaceSummary

    /// Places by how many photos they hold, and how many places there are in all for `query`.
    public func places(_ query: PhotoQuery, limit: Int, offset: Int = 0) throws(IndexError) -> (places: [PlaceSummary], totalCount: Int) {
        var (clauses, arguments) = Self.filters(for: query)
        try narrowToExactRegion(query, &clauses, &arguments)
        clauses.append(Listing.places.holds)
        let countSQL = "SELECT COUNT(DISTINCT photo.placeID) FROM photo WHERE \(clauses.joined(separator: " AND "))"
        let countArguments = arguments
        _ = arguments.append(contentsOf: [limit, offset])
        let sql = """
            SELECT place.id, place.name, place.region, place.country, place.latitude, place.longitude, COUNT(*) AS count
            FROM photo JOIN place ON place.id = photo.placeID
            WHERE \(clauses.joined(separator: " AND "))
            GROUP BY place.id ORDER BY count DESC, place.id LIMIT ? OFFSET ?
            """
        let statementArguments = arguments
        return try read { db in
            let places = try Row.fetchAll(db, sql: sql, arguments: statementArguments).map { row in
                PlaceSummary(
                    id: row["id"], name: row["name"], region: row["region"], country: row["country"],
                    count: row["count"], latitude: row["latitude"], longitude: row["longitude"],
                )
            }
            return (places, try Int.fetchOne(db, sql: countSQL, arguments: countArguments) ?? places.count)
        }
    }

    // MARK: Text

    /// Stills matching `query` whose text has not been read, with what reading them needs.
    public func pendingText(_ query: PhotoQuery, after rowID: Int64, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord)] {
        var (clauses, arguments) = Self.filters(for: query)
        clauses += ["photo.kind != 'video'", "photo.textRead = 0", "photo.rowid > ?"]
        _ = arguments.append(contentsOf: [rowID, limit])
        let sql = "SELECT photo.* FROM photo WHERE \(clauses.joined(separator: " AND ")) ORDER BY photo.rowid LIMIT ?"
        let statementArguments = arguments
        return try read { db in
            try Row.fetchAll(db, sql: sql, arguments: statementArguments).map { ($0["rowid"], Self.record($0)) }
        }
    }

    public func pendingTextNewestFirst(
        _ query: PhotoQuery, after cursor: PendingCursor?, limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        var (clauses, arguments) = Self.filters(for: query, preferDateOrder: true)
        clauses += ["photo.kind != 'video'", "photo.textRead = 0"]
        let statementArguments = arguments
        return try read { db in
            try Self.newestFirst(in: db, clauses: clauses, arguments: statementArguments, after: cursor, limit: limit)
        }
    }

    public func stillsNewestFirst(
        _ query: PhotoQuery, after cursor: PendingCursor?, limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        var (clauses, arguments) = Self.filters(for: query, preferDateOrder: true)
        clauses.append("photo.kind != 'video'")
        let statementArguments = arguments
        return try read { db in
            try Self.newestFirst(in: db, clauses: clauses, arguments: statementArguments, after: cursor, limit: limit)
        }
    }

    public func hasReadText() throws(IndexError) -> Bool {
        try read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM photo WHERE textRead = 1)") == true }
    }

    public func unreadText(among rows: [Int64]) throws(IndexError) -> Set<Int64> {
        guard !rows.isEmpty else { return [] }
        return try read { db in
            var unread = Set<Int64>()
            // SQLite allows 32,766 variables to a statement; a page is 256.
            for start in stride(from: 0, to: rows.count, by: 512) {
                let chunk = Array(rows[start..<min(start + 512, rows.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = "SELECT rowid FROM photo WHERE textRead = 0 AND kind != 'video' AND rowid IN (\(marks))"
                unread.formUnion(try Int64.fetchAll(db, sql: sql, arguments: StatementArguments(chunk)))
            }
            return unread
        }
    }

    public func saveText(_ results: [(rowID: Int64, text: String)]) throws(IndexError) {
        try write { db in
            for (rowID, text) in results {
                try db.execute(sql: "UPDATE photo SET textRead = 1 WHERE rowid = ?", arguments: [rowID])
                // A photo removed while it was read gets no text: its row id can go to another photo.
                guard db.changesCount > 0 else { continue }
                try db.execute(sql: "DELETE FROM photo_text WHERE rowid = ?", arguments: [rowID])
                if !text.isEmpty { try db.execute(sql: "INSERT INTO photo_text (rowid, text) VALUES (?, ?)", arguments: [rowID, text]) }
            }
        }
    }

    public typealias TextProgress = PoolIndex.TextProgress

    public func textProgress() throws(IndexError) -> TextProgress {
        return try read { db in
            TextProgress(
                read: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo WHERE textRead = 1") ?? 0,
                withText: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo_text") ?? 0,
            )
        }
    }

    public func holdsReadText() throws(IndexError) -> Bool {
        return try read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM photo_text)") == true }
    }

    public func text(of id: String) throws(IndexError) -> String? {
        return try read { db in
            try String.fetchOne(db, sql: """
                SELECT COALESCE(photo_text.text, '') FROM photo LEFT JOIN photo_text ON photo_text.rowid = photo.rowid
                WHERE photo.localIdentifier = ? AND photo.textRead = 1
                """, arguments: [id])
        }
    }

    /// Every word, quoted so FTS syntax in a query is taken literally; all must appear.
    static func ftsQuery(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " ")
    }

    // MARK: Creators

    public typealias CreatorProgress = PoolIndex.CreatorProgress

    public func creatorProgress() throws(IndexError) -> CreatorProgress {
        return try read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT COALESCE(SUM(creatorChecked = 2), 0) AS read, COUNT(creatorBundleID) AS found FROM photo
                """)
            return CreatorProgress(read: row?["read"] ?? 0, found: row?["found"] ?? 0)
        }
    }

    /// Photos matching `query` whose creator is unread at `depth`: 1, looked for in originals on
    /// this Mac; 2, read for good (from iCloud too).
    public func pendingCreators(_ query: PhotoQuery, depth: Int, after rowID: Int64, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord)] {
        var (clauses, arguments) = Self.filters(for: query)
        clauses += ["photo.kind != 'video'", "photo.creatorChecked < ?", "photo.rowid > ?"]
        _ = arguments.append(contentsOf: [depth, rowID, limit])
        let sql = "SELECT photo.* FROM photo WHERE \(clauses.joined(separator: " AND ")) ORDER BY rowid LIMIT ?"
        let statementArguments = arguments
        return try read { db in
            try Row.fetchAll(db, sql: sql, arguments: statementArguments).map { ($0["rowid"], Self.record($0)) }
        }
    }

    /// A found creator is final; a miss records how far the look went.
    public func saveCreators(_ results: [(rowID: Int64, creator: String?)], depth: Int) throws(IndexError) {
        try write { db in
            for result in results {
                try db.execute(
                    sql: "UPDATE photo SET creatorBundleID = ?, creatorChecked = MAX(creatorChecked, ?) WHERE rowid = ?",
                    arguments: [result.creator, result.creator == nil ? depth : 2, result.rowID],
                )
            }
        }
    }

    /// Streams every indexed video frame: the video's id, the frame's time and its vector.
    public func scanFrames(_ visit: (String, Double, UnsafeBufferPointer<Float16>) throws -> Void) throws(IndexError) {
        let signature = signature
        try read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT photo.localIdentifier, video_frame.time, video_frame.vector
                FROM video_frame JOIN photo ON photo.rowid = video_frame.photoID
                WHERE video_frame.signature = ?
                """, arguments: [signature])
            while let row = try rows.next() {
                let id: String = row["localIdentifier"], time: Double = row["time"]
                try row.withUnsafeData(named: "vector") { data in
                    guard let data else { return }
                    try data.withUnsafeBytes { raw in try visit(id, time, raw.bindMemory(to: Float16.self)) }
                }
            }
        }
    }

    /// A photo a listing removed while a lane held it has no row any more: what was made for it is dropped.
    static let whilePhotoIsHeld = "WHERE EXISTS (SELECT 1 FROM photo WHERE rowid = ?)"

    public func saveEmbeddings(_ vectors: [(rowID: Int64, vector: [Float])], failures: [(rowID: Int64, reason: String)]) throws(IndexError) {
        try write { db in
            let insertEmbedding = try db.cachedStatement(sql: "INSERT OR REPLACE INTO embedding (photoID, signature, vector) SELECT ?, ?, ? \(Self.whilePhotoIsHeld)")
            for (rowID, vector) in vectors {
                try insertEmbedding.execute(arguments: [rowID, signature, VectorCoding.encode(vector), rowID])
            }
            try Self.awaitWatches(vectors.map(\.rowID), db)
            for (rowID, reason) in failures {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO embedding_failure (photoID, signature, reason) SELECT ?, ?, ? \(Self.whilePhotoIsHeld)",
                    arguments: [rowID, reason == Self.unavailable ? "" : signature, reason, rowID],
                )
            }
        }
    }

    /// Lets photos that failed with this store's model try again, for example after iCloud downloaded them.
    public func clearFailures() throws(IndexError) {
        try write { db in
            try db.execute(sql: "DELETE FROM embedding_failure WHERE signature IN ('', ?)", arguments: [signature])
            try db.execute(sql: "UPDATE photo SET framesIndexed = 0 WHERE framesIndexed < 0")
        }
    }

    /// Counts only: the photos, those with a vector, and those with a failure and no vector, so a photo
    /// with both is never counted twice.
    public func remaining() throws(IndexError) -> Int {
        try read { db in
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo") ?? 0
            let embedded = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM embedding WHERE signature = ?", arguments: [signature]) ?? 0
            let failed = try Int.fetchOne(db, sql: """
                SELECT COUNT(DISTINCT photoID) FROM embedding_failure
                WHERE signature IN ('', ?)
                  AND NOT EXISTS (SELECT 1 FROM embedding WHERE embedding.photoID = embedding_failure.photoID AND embedding.signature = ?)
                """, arguments: [signature, signature]) ?? 0
            return max(0, total - embedded - failed)
        }
    }

    /// While a first listing is under way, `total` is the count its source gave ahead, so it does not grow as photos arrive.
    public func progress() throws(IndexError) -> IndexProgress {
        return try read { db in
            let total = (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo") ?? 0) + (try Self.unlisted(db))
            let embedded = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM embedding WHERE signature = ?", arguments: [signature]) ?? 0
            let failed = try Int.fetchOne(
                db, sql: "SELECT COUNT(DISTINCT photoID) FROM embedding_failure WHERE signature IN ('', ?)", arguments: [signature]) ?? 0
            // The R*Tree holds a row for each photo with a coordinate, and is far smaller to read than the photo table.
            let located = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo_location") ?? 0
            return IndexProgress(total: total, embedded: embedded, failed: failed, located: located)
        }
    }
}
