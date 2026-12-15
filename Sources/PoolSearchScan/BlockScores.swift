internal import Accelerate
import Foundation
@_spi(PoolCLI) import PoolSearch

/// How close each passing photo of a block of vectors is to a search's targets, worked out on every core. The same
/// arithmetic as `Search.dot` on one row: the half floats widened, then one dot product, so a photo scores the same
/// to the last bit whichever way it is read.
struct BlockScores: ~Copyable {
    /// By place in the block's passing photos: the closest of the targets.
    let closest: UnsafeMutableBufferPointer<Double>
    /// The closest of the excluded texts; nil without any.
    let excluded: UnsafeMutableBufferPointer<Double>?

    /// How many vectors one core scores before it takes the next run: short enough that the fast cores take more.
    private static let run = 1_024
    /// How many vectors are widened at once: about what a core's own cache holds.
    private static let tile = 32

    init(of block: borrowing VectorBlock, targets: [[Float]], excluded excludedTargets: [[Float]]) {
        let passing = block.passing, count = passing?.count ?? block.count, dimension = block.dimension
        let closest = UnsafeMutableBufferPointer<Double>.allocate(capacity: count)
        let excluded = excludedTargets.isEmpty ? nil : UnsafeMutableBufferPointer<Double>.allocate(capacity: count)
        // Each widened vector starts on a cache line, as one widened alone does.
        let rowFloats = (dimension + 15) & ~15, rowBytes = rowFloats * MemoryLayout<Float>.size
        let stored = (0..<count).isEmpty ? nil : UnsafeRawPointer(block.vector(at: 0).baseAddress), stride = block.stride, slots = block.count
        let vectorBytes = dimension * MemoryLayout<Float16>.size
        DispatchQueue.concurrentPerform(iterations: (count + Self.run - 1) / Self.run) { run in
            withUnsafeTemporaryAllocation(byteCount: Self.tile * rowBytes, alignment: 64) { scratch in
                guard let floats = scratch.baseAddress?.assumingMemoryBound(to: Float.self), let stored else { return }
                var position = run * Self.run
                let end = min(count, position + Self.run)
                while position < end {
                    let rows = min(Self.tile, end - position)
                    if let passing {
                        for row in 0..<rows { Self.widen(stored + passing[position + row] * stride, rows: 1, dimension: dimension, rowBytes: vectorBytes, into: floats + row * rowFloats, rowBytes) }
                    } else {
                        // vImage may read a row to the end of its `rowBytes`: the block's last vector has nothing after it.
                        let together = position + rows == slots ? rows - 1 : rows
                        Self.widen(stored + position * stride, rows: together, dimension: dimension, rowBytes: stride, into: floats, rowBytes)
                        if together < rows { Self.widen(stored + (position + together) * stride, rows: 1, dimension: dimension, rowBytes: vectorBytes, into: floats + together * rowFloats, rowBytes) }
                    }
                    for row in 0..<rows {
                        let vector = floats + row * rowFloats
                        closest[position + row] = targets.count == 1 ? Self.dot(targets[0], vector, dimension) : targets.reduce(-.infinity) { max($0, Self.dot($1, vector, dimension)) }
                        excluded?[position + row] = excludedTargets.reduce(-.infinity) { max($0, Self.dot($1, vector, dimension)) }
                    }
                    position += rows
                }
            }
        }
        self.closest = closest
        self.excluded = excluded
    }

    deinit {
        closest.deallocate()
        excluded?.deallocate()
    }

    /// `rows` stored vectors, each `rowBytes` after the one before, as floats.
    private static func widen(_ halves: UnsafeRawPointer, rows: Int, dimension: Int, rowBytes: Int, into floats: UnsafeMutablePointer<Float>, _ floatRowBytes: Int) {
        guard rows > 0 else { return }
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: halves), height: vImagePixelCount(rows), width: vImagePixelCount(dimension), rowBytes: rowBytes)
        var destination = vImage_Buffer(data: floats, height: vImagePixelCount(rows), width: vImagePixelCount(dimension), rowBytes: floatRowBytes)
        vImageConvert_Planar16FtoPlanarF(&source, &destination, vImage_Flags(kvImageNoFlags))
    }

    /// Zero for a target of another length, as a vector of another model scores.
    private static func dot(_ target: [Float], _ vector: UnsafePointer<Float>, _ dimension: Int) -> Double {
        guard target.count == dimension else { return 0 }
        var sum: Float = 0
        vDSP_dotpr(target, 1, vector, 1, &sum, vDSP_Length(dimension))
        return Double(sum)
    }
}
