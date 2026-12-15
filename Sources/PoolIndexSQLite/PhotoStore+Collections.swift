import Foundation
internal import GRDB
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) import PoolPlaces
@_spi(PoolCLI) public import PoolSearch
public import PoolSources

extension PhotoStore: SearchIndex { }

extension PhotoStore {
    // MARK: Names

    /// The query ready to run: every name it filters by exists, and each name in `PhotoQuery.places` is settled.
    /// The people it names are left to a `PeopleLookup`.
    ///
    /// A filter that names a place, category, album, source or event the index does not have throws,
    /// so a typo never reads as "no photos". A country, or a place with an outline, may hold none.
    ///
    /// A place's photos are the photos the place list files under it, which `places(_:limit:offset:)` counts and
    /// `placeNameClause` selects, so a name the list files any photo under means exactly those photos.
    /// Its outline means the place only when nothing is filed under the name (a district such as
    /// Kadıköy), and `resolvedFilters` then says the outline was used.
    public func settled(_ query: PhotoQuery) throws(IndexError) -> PhotoQuery {
        var query = query
        let candidates = query.placeCandidates
        query.placeCandidates = [:]
        var outlined = Set<String>()
        if !candidates.isEmpty {
            try read { db in
                for (name, outlines) in candidates.sorted(by: { $0.key < $1.key }) {
                    let filed = Self.placeNameClause([name])
                    if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM photo WHERE \(filed.sql))", arguments: StatementArguments(filed.keys)) == true {
                        query.places.insert(name)
                    } else {
                        query.resolution.placeAreas += outlines.flatMap(\.self).map { area in
                            var named = area
                            named.name = name
                            return named
                        }
                        outlined.insert(name)
                    }
                }
            }
        }
        try requireKnownNames(query)
        let asked = Set(candidates.keys).union(query.places).sorted()
        let places = try read { db in try asked.map { name in (name, try Self.resolution(of: name, db, countries: countries)) } }
        query.resolution.resolvedPlaces = places.compactMap { name, found in
            outlined.contains(name) ? nil : found.flatMap { $0.asTyped ? nil : ResolvedPlace(asked: name, places: Array($0.places.prefix(5))) }
        }
        query.resolution.resolvedFilters = places.map { name, found in
            outlined.contains(name)
                ? ResolvedFilter(filter: .place, asked: name, means: [name], outline: true)
                : ResolvedFilter(filter: .place, asked: name, means: found?.places ?? [name])
        }
            + (try namedCollections(query)) + query.resolution.resolvedFilters.filter { $0.filter == .person }
        query.resolution.placeNamedIDs = []
        if !query.places.isEmpty, !query.resolution.placeAreas.isEmpty {
            let names = Self.placeNameClause(query.places)
            query.resolution.placeNamedIDs = try read { db in
                try Set(String.fetchAll(db, sql: "SELECT localIdentifier FROM photo WHERE \(names.sql)", arguments: StatementArguments(names.keys)))
            }
        }
        return query
    }

    /// The albums and categories `query` names, as the index holds them.
    private func namedCollections(_ query: PhotoQuery) throws(IndexError) -> [ResolvedFilter] {
        guard !query.albums.isEmpty || !query.categories.isEmpty else { return [] }
        let names = categoryNames
        return try read { db in
            var resolved = [ResolvedFilter]()
            for album in query.albums.sorted() {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT DISTINCT id, title FROM album WHERE kind NOT IN ('person', 'me') AND (name_key(title) = ? OR id = ?) ORDER BY title, id
                    """, arguments: [album.nameKey, album])
                resolved.append(ResolvedFilter(filter: .album, asked: album, means: rows.map { $0["title"] }, ids: rows.map { $0["id"] }))
            }
            if !query.categories.isEmpty {
                let known = Set(try String.fetchAll(db, sql: "SELECT DISTINCT category FROM photo_category WHERE inPool")).union(names)
                for category in query.categories.sorted() {
                    let key = Self.categoryKey(category)
                    resolved.append(ResolvedFilter(filter: .category, asked: category, means: known.filter { Self.categoryKey($0) == key }.sorted()))
                }
            }
            return resolved
        }
    }

    /// What a name in `PhotoQuery.places` means in the index, and whether that is the name as typed: the one place
    /// of that name, alone or with its region and country. Nil when no place goes by the name.
    private static func resolution(of asked: String, _ db: Database, countries lookup: any CountryLookup) throws -> (places: [String], asTyped: Bool)? {
        let keys = placeKeys(asked)
        guard !keys.isEmpty else { return nil }
        let rows = try Row.fetchAll(db, sql: """
            SELECT name, region, country FROM place WHERE id IN (
                \(keys.map { _ in "SELECT placeID FROM place_name WHERE key = ?" }.joined(separator: " INTERSECT ")))
            ORDER BY population DESC
            """, arguments: StatementArguments(keys))
        guard !rows.isEmpty else { return nil }
        struct Found: Hashable { var name: String; var region: String?; var country: String? }
        let found = rows.map { Found(name: $0["name"], region: $0["region"], country: $0["country"]) }
        func line(_ parts: [String?]) -> String { parts.compactMap(\.self).joined(separator: ", ") }
        func folded(_ text: String) -> String { Places.key(text.replacingOccurrences(of: ",", with: " ")) }
        let typed = folded(asked)
        let countries = Set(found.compactMap(\.country)), regions = Set(found.map { [$0.region, $0.country] })
        let places: [String]
        if let country = countries.first, countries.count == 1, lookup.isCountry(asked) || Places.key(country) == typed {
            places = [country]
        } else if let region = regions.first, regions.count == 1, region[0].map(Places.key) == typed {
            places = [line(region)]
        } else {
            places = found.map { line([$0.name, $0.region, $0.country]) }
        }
        // One place going by the name as typed, alone or with its region and country, needs no saying.
        let first = places[0].split(separator: ",").first.map { Places.key(String($0)) }
        let isAsTyped = places.count == 1 && (first == typed || folded(places[0]) == typed)
        return (places, isAsTyped)
    }

    /// Up to five of `names` that look like what was typed.
    public static func close(_ value: String, among names: [String]) -> [String] {
        let wanted = value.lowercased()
        let near = names.filter { name in
            let name = name.lowercased()
            return name.contains(wanted) || wanted.contains(name) || name.hasPrefix(wanted.prefix(3))
        }
        return Array(Set(near).sorted().prefix(5))
    }

    private func requireKnownNames(_ query: PhotoQuery) throws(IndexError) {
        let notPerson = "kind NOT IN ('person', 'me')"
        try read { db in
            func exists(_ sql: String, _ arguments: StatementArguments) throws -> Bool {
                try Bool.fetchOne(db, sql: "SELECT EXISTS(\(sql))", arguments: arguments) == true
            }
            for place in query.places.sorted() where !countries.isCountry(place) {
                let keys = Self.placeKeys(place)
                if try !keys.isEmpty && exists(
                    keys.map { _ in "SELECT placeID FROM place_name WHERE key = ?" }.joined(separator: " INTERSECT "), StatementArguments(keys)) { continue }
                let names = try String.fetchAll(db, sql: "SELECT DISTINCT name FROM place")
                throw IndexError.unknownName(.place, place, known: Self.close(place, among: names))
            }
            if !query.sources.isEmpty {
                let known = try String.fetchAll(db, sql: "SELECT id FROM source UNION SELECT DISTINCT source FROM photo ORDER BY 1")
                for source in query.sources.sorted() where !known.contains(source) {
                    throw IndexError.unknownName(.source, source, known: known)
                }
            }
            for album in query.albums.sorted() {
                if try exists("SELECT 1 FROM album WHERE \(notPerson) AND (name_key(title) = ? OR id = ?)", [album.nameKey, album]) { continue }
                let names = try String.fetchAll(db, sql: "SELECT DISTINCT title FROM album WHERE \(notPerson)")
                throw IndexError.unknownName(.album, album, known: Self.close(album, among: names))
            }
            for event in query.events.sorted() {
                if try exists("SELECT 1 FROM photo WHERE eventID = ?", [event]) { continue }
                throw IndexError.unknownName(.event, "\(event)", known: [])
            }
            if !query.categories.isEmpty {
                let known = Set(try String.fetchAll(db, sql: "SELECT DISTINCT category FROM photo_category WHERE inPool"))
                    .union(categoryNames)
                let keys = Set(known.map(Self.categoryKey))
                for category in query.categories.sorted() where !keys.contains(Self.categoryKey(category)) {
                    // Nothing close: the whole list is short enough to give.
                    let near = Self.close(category, among: Array(known))
                    throw IndexError.unknownName(.category, category, known: near.isEmpty ? known.sorted() : near)
                }
            }
        }
    }

    // MARK: Albums

    public typealias AlbumSummary = PoolIndex.AlbumSummary

    /// Replaces the source's albums with `albums`; photos the index does not hold are skipped. With
    /// `keepingPeople`, person albums stay as they are: the source could not read its people this time.
    public func syncAlbums(_ albums: [PhotoAlbum], source: String, keepingPeople: Bool = false, saved: LibrarySaving = .ignored) throws(IndexError) {
        try write { db in
            let total = albums.reduce(0) { $0 + $1.photoIDs.count }
            var done = 0
            saved.row(0, of: total)
            try db.execute(
                sql: "DELETE FROM album WHERE source = ? AND (NOT ? OR kind NOT IN ('person', 'me'))", arguments: [source, keepingPeople])
            let insertAlbum = try db.cachedStatement(sql: "INSERT INTO album (source, id, title, kind) VALUES (?, ?, ?, ?)")
            let insertMember = try db.cachedStatement(
                sql: "INSERT OR IGNORE INTO album_photo (albumID, photoID) SELECT ?, rowid FROM photo WHERE localIdentifier = ?")
            for album in albums {
                try insertAlbum.execute(arguments: [source, album.id, album.title, album.kind.rawValue])
                let albumID = db.lastInsertedRowID
                for id in album.photoIDs {
                    try insertMember.execute(arguments: [albumID, id])
                    done += 1
                    saved.row(done, of: total)
                }
            }
        }
    }

    public func albums() throws(IndexError) -> [AlbumSummary] {
        return try read { db in
            try Row.fetchAll(db, sql: """
                SELECT album.source, album.id, album.title, album.kind, COUNT(album_photo.photoID) AS count
                FROM album LEFT JOIN album_photo ON album_photo.albumID = album.rowid
                GROUP BY album.rowid ORDER BY album.kind, album.title COLLATE NOCASE
                """).map { row in
                AlbumSummary(
                    source: row["source"], id: row["id"], title: row["title"],
                    kind: PhotoAlbum.Kind(rawValue: row["kind"]) ?? .album, count: row["count"],
                )
            }
        }
    }

    // MARK: Events

    /// Regroups every dated photo into events, writing only the photos whose event changed.
    @_spi(PoolCLI) public func rebuildEvents(grouped: LibrarySaving = .ignored) throws(IndexError) {
        try write { db in try Self.regroupEvents(db, grouped: grouped) }
    }

    /// `grouped` counts each dated photo twice: as it is read, and as its event is settled.
    static func regroupEvents(_ db: Database, grouped: LibrarySaving = .ignored) throws {
        let dated = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo WHERE creationDate IS NOT NULL") ?? 0
        var photos = [Events.Photo](), current = [Int64: Int64]()
        photos.reserveCapacity(dated)
        current.reserveCapacity(dated)
        grouped.row(0, of: 2 * dated)
        let rows = try Row.fetchCursor(db, sql: """
            SELECT rowid, creationDate, latitude, longitude, eventID FROM photo
            WHERE creationDate IS NOT NULL ORDER BY creationDate, rowid
            """)
        while let row = try rows.next() {
            let rowID: Int64 = row[0]
            let latitude: Double? = row[2], longitude: Double? = row[3]
            let location = latitude.flatMap { lat in longitude.map { Coordinate(latitude: lat, longitude: $0) } }
            photos.append(Events.Photo(rowID: rowID, date: row[1], location: location))
            if let event: Int64 = row[4] { current[rowID] = event }
            grouped.row(photos.count, of: 2 * dated)
        }
        let updateEvent = try db.cachedStatement(sql: "UPDATE photo SET eventID = ? WHERE rowid = ?")
        for (settled, (rowID, event)) in Events.group(photos).enumerated() {
            if current[rowID] != event { try updateEvent.execute(arguments: [event, rowID]) }
            grouped.row(dated + settled + 1, of: 2 * dated)
        }
    }

    /// SQL tests only the box of an area or a place outline, and a `PhotoQuery.boxes` box against coordinates the
    /// location index keeps rounded. A listing counts in SQL, so this narrows it to the photos that
    /// are really inside, as search does.
    func narrowToExactRegion(_ query: PhotoQuery, _ clauses: inout [String], _ arguments: inout StatementArguments) throws(IndexError) {
        guard query.hasRegion || !query.resolution.placeAreas.isEmpty else { return }
        var inside = [String]()
        try scan(query, withVectors: false) { record, _ in
            if query.containsRegion(record) { inside.append(record.id) }
        }
        guard let ids = try? JSONEncoder().encode(inside) else { throw .storage("the photos inside the region could not be listed") }
        clauses.append("photo.localIdentifier IN (SELECT value FROM json_each(?))")
        _ = arguments.append(contentsOf: [String(decoding: ids, as: UTF8.self)])
    }

    /// Events holding any photo that matches the query's filters, newest first, and how many there are in all.
    public func events(_ query: PhotoQuery, limit: Int, offset: Int = 0) throws(IndexError) -> (events: [EventSummary], totalCount: Int) {
        var (clauses, arguments) = Self.filters(for: query)
        try narrowToExactRegion(query, &clauses, &arguments)
        clauses.append(Listing.events.holds)
        let countSQL = "SELECT COUNT(DISTINCT photo.eventID) FROM photo WHERE \(clauses.joined(separator: " AND "))"
        let countArguments = arguments
        _ = arguments.append(contentsOf: [limit, offset])
        let sql = """
            SELECT photo.eventID, MIN(photo.creationDate) AS start, MAX(photo.creationDate) AS end, COUNT(*) AS count,
                   AVG(photo.latitude) AS latitude, AVG(photo.longitude) AS longitude,
                   (SELECT cover.localIdentifier FROM photo AS cover WHERE cover.rowid = photo.eventID) AS cover,
                   (SELECT other.placeName FROM photo AS other WHERE other.eventID = photo.eventID AND other.placeName IS NOT NULL
                    GROUP BY other.placeName ORDER BY COUNT(*) DESC LIMIT 1) AS place
            FROM photo WHERE \(clauses.joined(separator: " AND "))
            GROUP BY photo.eventID ORDER BY start DESC, photo.eventID DESC LIMIT ? OFFSET ?
            """
        let statementArguments = arguments
        return try read { db in
            let events = try Row.fetchAll(db, sql: sql, arguments: statementArguments).map { row in
                EventSummary(
                    id: row["eventID"], start: Date(timeIntervalSince1970: row["start"]), end: Date(timeIntervalSince1970: row["end"]),
                    count: row["count"], latitude: row["latitude"], longitude: row["longitude"], place: row["place"], cover: row["cover"] ?? "",
                )
            }
            return (events, try Int.fetchOne(db, sql: countSQL, arguments: countArguments) ?? events.count)
        }
    }
}
