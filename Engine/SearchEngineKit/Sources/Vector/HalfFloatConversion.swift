import Accelerate

// MARK: - HalfFloatConversion

/// Widens half floats to single precision with vImage's vectorised conversion.
enum HalfFloatConversion {

    /// Writes `source.count` floats to the front of `destination`, which must hold at least that many.
    static func widen(_ source: UnsafeBufferPointer<Float16>, into destination: UnsafeMutableBufferPointer<Float>) {
        guard let sourceBase = source.baseAddress, let destinationBase = destination.baseAddress, !source.isEmpty else {
            return
        }
        precondition(destination.count >= source.count)
        var input = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: sourceBase),
            height: 1,
            width: vImagePixelCount(source.count),
            rowBytes: source.count * MemoryLayout<Float16>.stride,
        )
        var output = vImage_Buffer(
            data: UnsafeMutableRawPointer(destinationBase),
            height: 1,
            width: vImagePixelCount(source.count),
            rowBytes: source.count * MemoryLayout<Float>.stride,
        )
        vImageConvert_Planar16FtoPlanarF(&input, &output, vImage_Flags(kvImageNoFlags))
    }
}
