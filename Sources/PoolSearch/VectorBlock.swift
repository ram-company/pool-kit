import Foundation
public import PoolSources

/// Every vector an index holds, side by side in one piece of memory, and which of them pass a query's filters: what
/// a search scores without reading a row. A photo is its slot, a place in the block; its id is asked for only once it
/// is among the best. Everything here is as the index was at one moment, and valid only inside the call that hands
/// the block over.
@_spi(PoolCLI) public struct VectorBlock {
    /// The length of each vector.
    public let dimension: Int
    /// The slots of the photos that pass the filters, each once. Nil when every slot does.
    public let passing: [Int]?
    /// Where each photo of `passing` was taken, in its order. Nil with `passing`: a query that tests a place filters.
    public let locations: [Coordinate?]?
    /// The slots, passing or not.
    public let count: Int
    /// The bytes from one slot's vector to the next slot's.
    public let stride: Int
    private let records: UnsafeRawBufferPointer
    private let vectorOffset: Int
    private let slotsOfIDs: ([String]) throws -> [String: Int]
    private let idsOfSlots: ([Int]) throws -> [Int: String]

    /// `records` holds one record of `stride` bytes per slot, its vector `dimension` half floats from `vectorOffset`.
    public init(
        records: UnsafeRawBufferPointer, stride: Int, vectorOffset: Int, dimension: Int, passing: [Int]?, locations: [Coordinate?]?,
        slots: @escaping ([String]) throws -> [String: Int], ids: @escaping ([Int]) throws -> [Int: String],
    ) {
        self.records = records
        self.stride = stride
        self.vectorOffset = vectorOffset
        self.dimension = dimension
        self.passing = passing
        self.locations = locations
        count = stride > 0 ? records.count / stride : 0
        slotsOfIDs = slots
        idsOfSlots = ids
    }

    /// The stored half-float vector of a slot.
    public func vector(at slot: Int) -> UnsafeBufferPointer<Float16> {
        UnsafeBufferPointer(start: records.baseAddress.map { ($0 + slot * stride + vectorOffset).assumingMemoryBound(to: Float16.self) }, count: dimension)
    }

    /// The slot of each of `ids` that has a vector, passing or not.
    public func slots(of ids: [String]) throws -> [String: Int] { try slotsOfIDs(ids) }

    /// The id of each of `slots`.
    public func ids(of slots: [Int]) throws -> [Int: String] { try idsOfSlots(slots) }
}

@available(*, unavailable)
extension VectorBlock: Sendable {}
