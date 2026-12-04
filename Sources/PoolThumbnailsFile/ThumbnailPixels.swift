internal import Compression
import CoreGraphics
import Foundation

/// A thumbnail's pixels as the file keeps them: BGRA, compressed with LZFSE. Not JPEG: thousands of small
/// JPEG encodes and decodes queued on the phone's hardware codec, and a full-size picture's own decode
/// on the main thread waited 460 ms behind them. From here a thumbnail inflates in tens of microseconds.
enum ThumbnailPixels {
    private static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)

    /// Decoded size in bytes: what the bitmap costs in memory, not the file it came from.
    static func decodedByteCount(of image: CGImage) -> Int {
        max(1, image.bytesPerRow * image.height)
    }

    /// The average of `image`, drawn down to 4 by 4 and the sixteen pixels averaged, as `0x01RRGGBB`.
    static func averageColor(of image: CGImage) -> UInt32? {
        let side = 4
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        var sums = [0, 0, 0]
        for pixel in 0..<(side * side) {
            for channel in 0..<3 { sums[channel] += Int(pixels[pixel * 4 + channel]) }
        }
        let count = side * side
        return 0x0100_0000 | UInt32(sums[0] / count) << 16 | UInt32(sums[1] / count) << 8 | UInt32(sums[2] / count)
    }

    static func color(_ packed: UInt32) -> CGColor? {
        guard packed & 0xFF00_0000 != 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let components = [CGFloat((packed >> 16) & 0xFF) / 255, CGFloat((packed >> 8) & 0xFF) / 255, CGFloat(packed & 0xFF) / 255, 1]
        return CGColor(colorSpace: space, components: components)
    }

    /// `image` at its own size, drawn into BGRA and compressed; nil when it has no pixels or does not compress.
    static func compressed(_ image: CGImage) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= Int(UInt16.max), height <= Int(UInt16.max) else { return nil }
        let count = width * height * 4
        var pixels = [UInt8](repeating: 0, count: count)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: bitmapInfo.rawValue,
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var packed = [UInt8](repeating: 0, count: count)
        let written = compression_encode_buffer(&packed, count, pixels, count, nil, COMPRESSION_LZFSE)
        return written > 0 ? Data(packed[..<written]) : nil
    }

    /// The picture `compressed` holds, when it inflates to exactly `width` by `height` pixels.
    static func image(inflating compressed: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, !compressed.isEmpty else { return nil }
        let count = width * height * 4
        // One byte more than the picture needs: a stream that holds more fills it, and is refused.
        var pixels = Data(count: count + 1)
        let written = pixels.withUnsafeMutableBytes { destination -> Int in
            compressed.withUnsafeBytes { source -> Int in
                guard let to = destination.bindMemory(to: UInt8.self).baseAddress, let from = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(to, count + 1, from, source.count, nil, COMPRESSION_LZFSE)
            }
        }
        pixels.count = count
        guard written == count, let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: bitmapInfo, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
