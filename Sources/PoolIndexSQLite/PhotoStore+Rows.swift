import Foundation
internal import GRDB
@_spi(PoolCLI) package import PoolIndex
@_spi(PoolCLI) package import PoolSearch
import PoolSources
internal import SQLite3

extension PhotoStore: RowScanning {
    /// One read transaction for the whole of `body`: the rows it scores and the ids it then asks for are of one moment.
    package func scanningRows<Result>(_ query: PhotoQuery, _ body: (RowScan) throws -> Result) throws(IndexError) -> Result? {
        let signature = signature
        return try read { db in
            try body(RowScan(
                vectors: { visit in
                    let (clauses, arguments) = Self.filters(for: query)
                    // Without filters every vector of the model passes, and its own table holds all a search scores.
                    guard !clauses.isEmpty else {
                        return try Self.step(db, sql: "SELECT photoID, vector FROM embedding WHERE +signature = ?", arguments: [signature]) { row in
                            visit(sqlite3_column_int64(row, 0), nil, Self.vector(row, 1))
                        }
                    }
                    // The photos that pass first, from their own table, then their vectors: one by one when they
                    // are few, else from the vectors' table read through, which is the faster for a large share.
                    var passing = [Int64: Coordinate?]()
                    try Self.step(db, sql: "SELECT rowid, latitude, longitude FROM photo WHERE " + clauses.joined(separator: " AND "), arguments: arguments) { row in
                        let located = sqlite3_column_type(row, 1) != SQLITE_NULL && sqlite3_column_type(row, 2) != SQLITE_NULL
                        passing[sqlite3_column_int64(row, 0)] = located ? Coordinate(latitude: sqlite3_column_double(row, 1), longitude: sqlite3_column_double(row, 2)) : nil
                    }
                    guard passing.count > Self.fewRows else {
                        let vector = try db.makeStatement(sql: "SELECT vector FROM embedding WHERE photoID = ? AND signature = ?")
                        for (photo, location) in passing {
                            try Self.step(vector, arguments: [photo, signature], in: db) { row in visit(photo, location, Self.vector(row, 0)) }
                        }
                        return
                    }
                    try Self.step(db, sql: "SELECT photoID, vector FROM embedding WHERE +signature = ?", arguments: [signature]) { row in
                        let photo = sqlite3_column_int64(row, 0)
                        if let location = passing[photo] { visit(photo, location, Self.vector(row, 1)) }
                    }
                },
                rows: { ids in
                    var rows = [String: Int64]()
                    for chunk in Self.chunks(of: ids) {
                        let found = try Row.fetchCursor(
                            db, sql: "SELECT localIdentifier, rowid FROM photo WHERE localIdentifier IN (\(databaseQuestionMarks(count: chunk.count)))",
                            arguments: StatementArguments(chunk))
                        while let row = try found.next() { rows[row[0]] = row[1] }
                    }
                    return rows
                },
                ids: { rows in
                    var ids = [Int64: String]()
                    for chunk in Self.chunks(of: Array(Set(rows))) {
                        let found = try Row.fetchCursor(
                            db, sql: "SELECT rowid, localIdentifier FROM photo WHERE rowid IN (\(databaseQuestionMarks(count: chunk.count)))",
                            arguments: StatementArguments(chunk))
                        while let row = try found.next() { ids[row[0]] = row[1] }
                    }
                    return ids
                },
                stored: { ids in
                    var vectors = [String: [Float]]()
                    for chunk in Self.chunks(of: ids) {
                        let found = try Row.fetchCursor(
                            db, sql: """
                                SELECT photo.localIdentifier, embedding.vector
                                FROM photo CROSS JOIN embedding ON embedding.photoID = photo.rowid AND embedding.signature = ?
                                WHERE photo.localIdentifier IN (\(databaseQuestionMarks(count: chunk.count)))
                                """,
                            arguments: [signature] + StatementArguments(chunk))
                        while let row = try found.next() { vectors[row[0]] = VectorCoding.decode(row[1]) }
                    }
                    return vectors
                }))
        }
    }

    /// `values` in runs short enough for one statement's bound values.
    private static func chunks<Value>(of values: [Value]) -> [ArraySlice<Value>] {
        stride(from: 0, to: values.count, by: 500).map { values[$0..<min($0 + 500, values.count)] }
    }

    /// The half floats of a vector column, as SQLite holds them: valid until the statement's next step.
    private static func vector(_ row: OpaquePointer, _ column: Int32) -> UnsafeBufferPointer<Float16> {
        UnsafeBufferPointer(
            start: sqlite3_column_blob(row, column)?.assumingMemoryBound(to: Float16.self),
            count: Int(sqlite3_column_bytes(row, column)) / MemoryLayout<Float16>.size)
    }

    /// Up to this many passing photos have their vectors looked up one by one. Measured on 50,000 photos, where
    /// reading the whole table costs about what 3,000 lookups do.
    private static let fewRows = 2_048

    /// Steps a statement row by row with SQLite's own column readers: making a row value of each of tens of
    /// thousands of rows costs several times the read.
    private static func step(_ db: Database, sql: String, arguments: StatementArguments, _ visit: (OpaquePointer) -> Void) throws {
        try step(db.makeStatement(sql: sql), arguments: arguments, in: db, visit)
    }

    private static func step(_ statement: Statement, arguments: StatementArguments, in db: Database, _ visit: (OpaquePointer) -> Void) throws {
        try statement.setArguments(arguments)
        defer { sqlite3_reset(statement.sqliteStatement) }
        while true {
            switch sqlite3_step(statement.sqliteStatement) {
            case SQLITE_ROW: visit(statement.sqliteStatement)
            case SQLITE_DONE: return
            case let code: throw DatabaseError(resultCode: ResultCode(rawValue: code), message: String(cString: sqlite3_errmsg(db.sqliteConnection)))
            }
        }
    }
}
