import Foundation
internal import GRDB
internal import SQLite3
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) public import PoolSearch
import PoolSources

extension PhotoStore {
    /// Changes whenever a vector is stored, replaced or removed: two reads that see the same mark see the same vectors.
    static func vectorMark(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT mark FROM vector_mark") ?? 0
    }

    /// How many vectors have left the index, ever.
    static func vectorsRemoved(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT removed FROM vector_mark") ?? 0
    }

    /// Runs `body` with the model's vectors as one block and the photos that pass `query`'s filters, all read at one
    /// moment of the index. The block is the file beside the index: mapped as it is while it matches the index, and
    /// otherwise brought up to it first under the file's lock. Nil when the index holds no vector of the model, or
    /// the file cannot be kept (a folder that cannot be written, another process holding its lock): `scanVectors` then
    /// reads the same vectors from the rows.
    public func withVectorBlock<Result>(_ query: PhotoQuery, _ body: (VectorBlock) throws -> Result) throws(IndexError) -> Result? {
        guard vectors.isUsable else { return nil }
        let current: Result?? = try read { db in
            guard let mapping = vectors.mapping(at: try Self.vectorMark(db)) else { return nil }
            return try body(Self.block(of: mapping, passing: query, db: db))
        }
        if let current { return current }
        let signature = signature
        do {
            // The lock first, the read second: the file can then only be behind what the read sees, never ahead of it.
            let brought: Result?? = try vectors.locked {
                try read { db in
                    let mapping: VectorMapping?
                    do {
                        mapping = try vectors.broughtUp(to: Self.vectorMark(db), signature: signature, db: db)
                    } catch is VectorFile.Unusable {
                        vectors.giveUp()
                        return nil
                    }
                    return try mapping.map { try body(Self.block(of: $0, passing: query, db: db)) }
                }
            }
            return brought ?? nil
        } catch let error as IndexError {
            throw error
        } catch {
            throw Self.storageFailure(error)
        }
    }

    private static func block(of mapping: VectorMapping, passing query: PhotoQuery, db: Database) throws -> VectorBlock {
        let (clauses, arguments) = filters(for: query)
        var passing: [Int]?, locations: [Coordinate?]?
        if !clauses.isEmpty {
            let slots = mapping.slotsByRow
            var found = [Int](), places = [Coordinate?]()
            try VectorFile.step(db, sql: "SELECT photo.rowid, photo.latitude, photo.longitude FROM photo WHERE " + clauses.joined(separator: " AND "), arguments: arguments) { row in
                // A photo without a vector of the model has no slot.
                guard let slot = slots[sqlite3_column_int64(row, 0)] else { return }
                found.append(slot)
                let located = sqlite3_column_type(row, 1) != SQLITE_NULL && sqlite3_column_type(row, 2) != SQLITE_NULL
                places.append(located ? Coordinate(latitude: sqlite3_column_double(row, 1), longitude: sqlite3_column_double(row, 2)) : nil)
            }
            (passing, locations) = (found, places)
        }
        return VectorBlock(
            records: mapping.records, stride: mapping.stride, vectorOffset: VectorMapping.vectorOffset, dimension: mapping.dimension,
            passing: passing, locations: locations,
            slots: { ids in
                guard !ids.isEmpty else { return [:] }
                let slots = mapping.slotsByRow
                var found = [String: Int]()
                for start in stride(from: 0, to: ids.count, by: 500) {
                    let chunk = ids[start..<min(start + 500, ids.count)]
                    let rows = try Row.fetchCursor(
                        db, sql: "SELECT rowid, localIdentifier FROM photo WHERE localIdentifier IN (\(databaseQuestionMarks(count: chunk.count)))",
                        arguments: StatementArguments(chunk))
                    while let row = try rows.next() {
                        if let slot = slots[row[0]] { found[row[1]] = slot }
                    }
                }
                return found
            },
            ids: { slots in
                var found = [Int: String]()
                for start in stride(from: 0, to: slots.count, by: 500) {
                    let chunk = slots[start..<min(start + 500, slots.count)]
                    let slotOfRow = Dictionary(chunk.map { (mapping.rowID(at: $0), $0) }, uniquingKeysWith: { first, _ in first })
                    let rows = try Row.fetchCursor(
                        db, sql: "SELECT rowid, localIdentifier FROM photo WHERE rowid IN (\(databaseQuestionMarks(count: slotOfRow.count)))",
                        arguments: StatementArguments(Array(slotOfRow.keys)))
                    while let row = try rows.next() {
                        if let slot = slotOfRow[row[0]] { found[slot] = row[1] }
                    }
                }
                return found
            })
    }
}
