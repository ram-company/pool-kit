public import PoolSources

/// An index that can hand a search its vectors by row, with no id: an id costs a string for every photo, and a search
/// needs the ids of the few it ranks best. `body` sees the index as it is at one moment.
@_spi(PoolCLI) public protocol RowScanning<Failure>: Sendable {
    associatedtype Failure: Error

    /// Nil, with `body` not run, from an index that stands for another which cannot scan by row.
    func scanningRows<Result>(_ query: PhotoQuery, _ body: (RowScan) throws -> Result) throws(Failure) -> Result?
}

/// One moment of an index, by row. Valid only inside the call that hands it over.
@_spi(PoolCLI) public struct RowScan {
    /// Visits the row, the place and the stored half-float vector of each photo that passes the query's filters and
    /// has a vector. The place is read when the query filters; one that tests a place always does, by its boxes.
    public let vectors: ((_ row: Int64, _ location: Coordinate?, _ vector: UnsafeBufferPointer<Float16>) -> Void) throws -> Void
    /// The row of each of the ids the index holds.
    public let rows: ([String]) throws -> [String: Int64]
    /// The id of each of the rows.
    public let ids: ([Int64]) throws -> [Int64: String]
    /// The stored vector of each of the ids that has one.
    public let stored: ([String]) throws -> [String: [Float]]

    public init(
        vectors: @escaping ((Int64, Coordinate?, UnsafeBufferPointer<Float16>) -> Void) throws -> Void, rows: @escaping ([String]) throws -> [String: Int64],
        ids: @escaping ([Int64]) throws -> [Int64: String], stored: @escaping ([String]) throws -> [String: [Float]],
    ) {
        self.vectors = vectors
        self.rows = rows
        self.ids = ids
        self.stored = stored
    }
}

@available(*, unavailable) extension RowScan: Sendable { }
