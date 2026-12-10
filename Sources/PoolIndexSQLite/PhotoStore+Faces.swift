import Foundation
internal import GRDB
@_spi(PoolCLI) public import PoolFaces
@_spi(PoolCLI) public import PoolIndex
public import PoolSearch
public import PoolSources

extension PhotoStore {
    // MARK: Reading faces

    /// Stills matching `query` that no pass of this source and revision has read for faces.
    /// Newest first, as embeddings are read: the people in recent photos show up first.
    public func pendingFaces(
        _ query: PhotoQuery, source: String, revision: String, after cursor: PendingCursor?, limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        var (clauses, arguments) = Self.filters(for: query, preferDateOrder: true)
        clauses += [
            "photo.kind != 'video'",
            "NOT EXISTS (SELECT 1 FROM face_pass WHERE face_pass.photoID = photo.rowid AND face_pass.source = ? AND face_pass.revision = ?)",
        ]
        _ = arguments.append(contentsOf: [source, revision])
        let statementArguments = arguments
        return try read { db in
            try Self.newestFirst(in: db, clauses: clauses, arguments: statementArguments, after: cursor, limit: limit)
        }
    }

    /// How many stills matching `query` have no face pass of `source` at `revision`. Uses SQL `COUNT(*)`
    /// when `query` needs no exact region test, avoiding hydrating every pending `PhotoRecord`.
    public func pendingFaceCount(_ query: PhotoQuery, source: String, revision: String) throws(IndexError) -> Int {
        // As `narrowToExactRegion`: the index's boxes only bound an area, a place's outline or a box's exact edges.
        guard !query.hasRegion, query.resolution.placeAreas.isEmpty else {
            var count = 0
            var cursor: PendingCursor?
            while true {
                if Task.isCancelled { throw .cancelled }
                let rows = try pendingFaces(query, source: source, revision: revision, after: cursor, limit: 1024)
                guard let last = rows.last else { return count }
                count += rows.count { query.containsRegion($0.record) }
                cursor = last.cursor
            }
        }
        var (clauses, arguments) = Self.filters(for: query)
        clauses += [
            "photo.kind != 'video'",
            "NOT EXISTS (SELECT 1 FROM face_pass WHERE face_pass.photoID = photo.rowid AND face_pass.source = ? AND face_pass.revision = ?)",
        ]
        _ = arguments.append(contentsOf: [source, revision])
        let sql = "SELECT COUNT(*) FROM photo WHERE \(clauses.joined(separator: " AND "))"
        let statementArguments = arguments
        return try read { db in try Int.fetchOne(db, sql: sql, arguments: statementArguments) ?? 0 }
    }

    /// Stores what one read of each photo found. A face already known by its box keeps its row, so
    /// a second model adds its vector beside the first's; a face no read finds again is left alone.
    public func saveFaces(_ results: [(rowID: Int64, faces: [FoundFace])], source: String, revision: String) throws(IndexError) {
        try write { db in
            let photoExists = try db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM photo WHERE rowid = ?)")
            let knownFaces = try db.cachedStatement(sql: "SELECT rowid, x, y, width, height FROM face WHERE photoID = ?")
            let updateFace = try db.cachedStatement(sql: """
                UPDATE face SET x = ?, y = ?, width = ?, height = ?, pixels = ?, quality = ?, roll = ?, yaw = ?, pitch = ?,
                                sharpness = ?, eyeOpenness = ? WHERE rowid = ?
                """)
            let insertFace = try db.cachedStatement(sql: """
                INSERT INTO face (photoID, x, y, width, height, pixels, quality, roll, yaw, pitch, sharpness, eyeOpenness)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let saveVector = try db.cachedStatement(sql: """
                INSERT OR REPLACE INTO face_vector (faceID, source, revision, confidence, vector) VALUES (?, ?, ?, ?, ?)
                """)
            let savePass = try db.cachedStatement(sql: "INSERT OR REPLACE INTO face_pass (photoID, source, revision) VALUES (?, ?, ?)")
            for (photoID, faces) in results {
                // A photo removed while it was read gets no faces: its row id can go to another photo.
                guard try Bool.fetchOne(photoExists, arguments: [photoID]) == true else { continue }
                if !faces.isEmpty {
                    var known = try Row.fetchAll(knownFaces, arguments: [photoID]).map { row in
                        (id: row[0] as Int64, box: FaceBox(x: row[1], y: row[2], width: row[3], height: row[4]))
                    }
                    for face in faces {
                        let nearest = known.indices.max { known[$0].box.overlap(face.box) < known[$1].box.overlap(face.box) }
                        let faceID: Int64
                        let measures: StatementArguments = [
                            face.box.x, face.box.y, face.box.width, face.box.height, face.pixels,
                            face.quality, face.roll, face.yaw, face.pitch, face.sharpness, face.eyeOpenness,
                        ]
                        if let nearest, known[nearest].box.overlap(face.box) >= FaceAnchor.minimumOverlap {
                            faceID = known.remove(at: nearest).id
                            try updateFace.execute(arguments: measures + [faceID])
                        } else {
                            try insertFace.execute(arguments: [photoID] + measures)
                            faceID = db.lastInsertedRowID
                        }
                        guard let vector = face.vector else { continue }
                        try saveVector.execute(arguments: [faceID, vector.source, vector.revision, vector.confidence, VectorCoding.encode(vector.values)])
                    }
                }
                try savePass.execute(arguments: [photoID, source, revision])
            }
        }
    }

    /// The source whose vectors grouping reads, and their revision: the first of `sources` with any
    /// vector, at the revision most of its vectors have.
    public func faceSource(among sources: [String]) throws(IndexError) -> (source: String, revision: String)? {
        return try read { db in
            for source in sources {
                if let revision = try String.fetchOne(db, sql: """
                    SELECT revision FROM face_vector WHERE source = ? GROUP BY revision ORDER BY COUNT(*) DESC, revision DESC LIMIT 1
                    """, arguments: [source]) { return (source, revision) }
            }
            return nil
        }
    }

    /// The source and revision the groups are made from, as one pair: the pair the stored grouping
    /// was made from, which is what every reader uses, so faces, vectors and group numbers are of
    /// one model at one revision. A pass that just read with another pair (`preferred`: another
    /// model, or a new revision of the same) takes over once it has at least as many vectors as the
    /// stored pair still has: a pass over a few photos under a new revision must not shrink
    /// everyone to those photos. With nothing stored, the first of the `known` models that has vectors.
    public func groupingSource(known: [String], preferring preferred: (source: String, revision: String)?) throws(IndexError) -> (source: String, revision: String)? {
        let state = try peopleState()
        let stored = state["source"].flatMap { source in state["revision"].map { (source: source, revision: $0) } }
        var storedCount = 0
        if let stored { storedCount = try faceVectorCount(source: stored.source, revision: stored.revision) }
        if let preferred, known.contains(preferred.source) {
            let count = try faceVectorCount(source: preferred.source, revision: preferred.revision)
            if count > 0, count >= storedCount || stored?.source != preferred.source { return preferred }
        }
        if let stored, known.contains(stored.source), storedCount > 0 { return stored }
        return try faceSource(among: known)
    }

    func faceVectorCount(source: String, revision: String) throws(IndexError) -> Int {
        return try read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM face_vector WHERE source = ? AND revision = ?", arguments: [source, revision]) ?? 0
        }
    }

    /// What the faces and vectors of a pair are, in a few numbers that change whenever any of them
    /// does: how many faces and vectors, the sum of the vectors' face rows, and the sums of the
    /// measures the gate reads.
    public func faceFingerprint(source: String, revision: String) throws(IndexError) -> String {
        return try read { db in
            let vectors = try Row.fetchOne(db, sql: """
                SELECT COUNT(*), COALESCE(SUM(faceID), 0), COALESCE(SUM(confidence), 0) FROM face_vector WHERE source = ? AND revision = ?
                """, arguments: [source, revision])
            let faces = try Row.fetchOne(db, sql: """
                SELECT COUNT(*), COALESCE(SUM(pixels), 0), COALESCE(SUM(quality), 0), COALESCE(SUM(ABS(yaw)), 0), COALESCE(SUM(sharpness), 0),
                       COALESCE(SUM(x + y + width + height), 0) FROM face
                """)
            return [vectors, faces].compactMap(\.self).map { row in row.databaseValues.map(\.description).joined(separator: ",") }.joined(separator: ";")
        }
    }

    private static let faceColumns = """
        face.rowid AS faceID, face.photoID, photo.localIdentifier, face.x, face.y, face.width, face.height, face.pixels,
        face.quality, face.roll, face.yaw, face.pitch, face.sharpness, face.eyeOpenness
        """

    private static func face(_ row: Row) -> FaceRecord {
        FaceRecord(
            id: row["faceID"], photoRow: row["photoID"], photo: row["localIdentifier"],
            box: FaceBox(x: row["x"], y: row["y"], width: row["width"], height: row["height"]), pixels: row["pixels"],
            quality: row["quality"], roll: row["roll"], yaw: row["yaw"], pitch: row["pitch"], sharpness: row["sharpness"],
            eyeOpenness: row["eyeOpenness"], confidence: row["confidence"], hasVector: (row["hasVector"] as Bool?) ?? false,
        )
    }

    /// Every face, by row, saying whether it has a vector of `source` at `revision`.
    public func faces(source: String?, revision: String?) throws(IndexError) -> [FaceRecord] {
        return try read { db in
            try Row.fetchAll(db, sql: """
                SELECT \(Self.faceColumns), face_vector.confidence, face_vector.faceID IS NOT NULL AS hasVector
                FROM face JOIN photo ON photo.rowid = face.photoID
                LEFT JOIN face_vector ON face_vector.faceID = face.rowid AND face_vector.source = ? AND face_vector.revision = ?
                ORDER BY face.rowid
                """, arguments: [source, revision]).map(Self.face)
        }
    }

    /// The vectors of `source` at `revision` for the faces `keep` lets in, as rows for grouping.
    public func faceVectorRows(source: String, revision: String, keep: (Int64) -> Bool) throws(IndexError) -> FaceVectorRows {
        return try read { db in
            var ids = [Int64](), values = [Float](), dimension = 0
            let rows = try Row.fetchCursor(db, sql: "SELECT faceID, vector FROM face_vector WHERE source = ? AND revision = ? ORDER BY faceID", arguments: [source, revision])
            while let row = try rows.next() {
                let id: Int64 = row[0]
                guard keep(id) else { continue }
                let vector = VectorCoding.decode(row[1])
                if dimension == 0 { dimension = vector.count }
                guard vector.count == dimension else { continue }
                ids.append(id)
                values += vector
            }
            return FaceVectorRows(ids: ids, dimension: dimension, values: values)
        }
    }

    // MARK: Groups

    /// Each grouped face's group number.
    public func faceGroups() throws(IndexError) -> [Int64: Int] {
        return try read { db in
            var groups = [Int64: Int]()
            let rows = try Row.fetchCursor(db, sql: "SELECT faceID, groupID FROM face_group")
            while let row = try rows.next() { groups[row[0]] = row[1] }
            return groups
        }
    }

    /// Replaces the grouping, with what it was made from.
    public func saveFaceGroups(_ groups: [Int64: Int], state: [String: String]) throws(IndexError) {
        try write { db in
            try db.execute(sql: "DELETE FROM face_group")
            let insertGroup = try db.cachedStatement(sql: """
                INSERT OR IGNORE INTO face_group (faceID, groupID) SELECT ?, ? WHERE EXISTS (SELECT 1 FROM face WHERE rowid = ?)
                """)
            for (face, group) in groups {
                try insertGroup.execute(arguments: [face, group, face])
            }
            let saveState = try db.cachedStatement(sql: "INSERT OR REPLACE INTO people_state (key, value) VALUES (?, ?)")
            for (key, value) in state {
                try saveState.execute(arguments: [key, value])
            }
        }
    }

    public func peopleState() throws(IndexError) -> [String: String] {
        return try read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT key, value FROM people_state").map { ($0[0] as String, $0[1] as String) })
        }
    }

    // MARK: Faces a source names

    /// Replaces the faces `source` knows by name; faces in photos the index does not hold are skipped.
    public func syncNamedFaces(_ faces: [NamedFace], source: String) throws(IndexError) {
        try write { db in
            try db.execute(sql: "DELETE FROM named_face WHERE photoID IN (SELECT rowid FROM photo WHERE source = ?)", arguments: [source])
            let insertNamed = try db.cachedStatement(sql: """
                INSERT INTO named_face (photoID, person, name, isOwner, x, y)
                SELECT rowid, ?, ?, ?, ?, ? FROM photo WHERE localIdentifier = ? AND source = ?
                """)
            for face in faces {
                try insertNamed.execute(arguments: [face.person, face.name, face.isOwner, face.x, face.y, face.photo, source])
            }
        }
    }

    public func namedFaces() throws(IndexError) -> [(photoRow: Int64, face: NamedFace)] {
        return try read { db in
            try Row.fetchAll(db, sql: """
                SELECT named_face.*, photo.localIdentifier FROM named_face JOIN photo ON photo.rowid = named_face.photoID
                """).map { row in
                (row["photoID"], NamedFace(
                    person: row["person"], name: row["name"], isOwner: row["isOwner"], photo: row["localIdentifier"],
                    x: row["x"], y: row["y"]))
            }
        }
    }

    /// People a source names, as albums of kind `person` or `me`, with the rows of their photos.
    public func namedPeople() throws(IndexError) -> [(id: String, name: String, isOwner: Bool, photoRows: [Int64])] {
        return try read { db in
            var people = [Int64: (id: String, name: String, isOwner: Bool, photoRows: [Int64])]()
            let rows = try Row.fetchCursor(db, sql: """
                SELECT album.rowid, album.id, album.title, album.kind, album_photo.photoID
                FROM album LEFT JOIN album_photo ON album_photo.albumID = album.rowid WHERE album.kind IN ('person', 'me')
                ORDER BY album.rowid, album_photo.photoID
                """)
            while let row = try rows.next() {
                let key: Int64 = row[0]
                var person = people[key] ?? (row[1], row[2], (row[3] as String) == "me", [])
                if let photo: Int64 = row[4] { person.photoRows.append(photo) }
                people[key] = person
            }
            return people.sorted { $0.key < $1.key }.map(\.value)
        }
    }

    /// For each photo in an album of one of `kinds`, the albums it is in, by the album's own id.
    public func photoLabels(kinds: [String]) throws(IndexError) -> [Int64: Set<String>] {
        return try read { db in
            var labels = [Int64: Set<String>]()
            let rows = try Row.fetchCursor(db, sql: """
                SELECT album_photo.photoID, album.id FROM album_photo JOIN album ON album.rowid = album_photo.albumID
                WHERE album.kind IN (\(databaseQuestionMarks(count: kinds.count)))
                """, arguments: StatementArguments(kinds))
            while let row = try rows.next() { labels[row[0], default: []].insert(row[1]) }
            return labels
        }
    }

    /// The rows of these photos, by id.
    public func photoRows(ids: [String]) throws(IndexError) -> [String: Int64] {
        guard !ids.isEmpty else { return [:] }
        guard let list = try? JSONEncoder().encode(ids) else { throw .storage("the photos could not be listed") }
        return try read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: """
                SELECT localIdentifier, rowid FROM photo WHERE localIdentifier IN (SELECT value FROM json_each(?))
                """, arguments: [String(decoding: list, as: UTF8.self)]).map { ($0[0] as String, $0[1] as Int64) })
        }
    }

    public typealias FaceProgress = PoolIndex.FaceProgress

    public func faceProgress() throws(IndexError) -> FaceProgress {
        return try read { db in
            FaceProgress(
                photosRead: try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT photoID) FROM face_pass") ?? 0,
                faces: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM face") ?? 0,
                grouped: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM face_group") ?? 0,
                groups: try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT groupID) FROM face_group") ?? 0,
            )
        }
    }
}
