import CoreGraphics
import Darwin
import Foundation
import PoolSources
@testable import PoolThumbnailsFile
import Testing

/// Disk, memory and time of the store at a library's size, on synthetic thumbnails. Off unless
/// `POOL_THUMBNAIL_MEASURE` names the entry counts, as `10000,100000`; it prints what it measured.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["POOL_THUMBNAIL_MEASURE"] != nil))
struct FileThumbnailStoreMeasurements {
    @Test func measure() async throws {
        let counts = (ProcessInfo.processInfo.environment["POOL_THUMBNAIL_MEASURE"] ?? "").split(separator: ",").compactMap { Int($0) }
        for count in counts { try await measure(count: count) }
    }

    private func measure(count: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "thumbnail-measure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let pictures = try (0..<64).map { try photoLike(seed: UInt64($0)) }
        let footprintBefore = footprint()
        var peak = footprintBefore
        let store = FileThumbnailStore(directory: directory)
        let writeStart = ContinuousClock.now
        for index in 0..<count {
            store.insert(pictures[index % pictures.count], for: key(index))
            // The store drops what arrives faster than it writes; a pass waits for it the same way.
            if index % 32 == 31 { await store.flush() }
            if index % 1000 == 0 { peak = max(peak, footprint()) }
        }
        await store.flush()
        let writing = ContinuousClock.now - writeStart
        let usage = store.usage

        let openStart = ContinuousClock.now
        let relaunched = FileThumbnailStore(directory: directory)
        let first = await relaunched.thumbnail(for: key(usage.storedCount - 1))
        let firstRead = ContinuousClock.now - openStart

        let reads = Swift.min(2000, usage.storedCount)
        let readStart = ContinuousClock.now
        var found = 0
        for index in 0..<reads where await relaunched.thumbnail(for: key((index * 7919) % usage.storedCount)) != nil { found += 1 }
        let fromDisk = (ContinuousClock.now - readStart) / Swift.max(reads, 1)
        let cachedStart = ContinuousClock.now
        for _ in 0..<reads { _ = relaunched.cached(key((reads - 1) * 7919 % usage.storedCount)) }
        let fromMemory = (ContinuousClock.now - cachedStart) / Swift.max(reads, 1)
        peak = max(peak, footprint())

        print("""
            thumbnail store, \(count) entries asked
              stored on disk: \(usage.storedCount), file \(usage.diskBytes / 1024 / 1024) MB (limit 256 MB)
              write: \(writing) in all, \(writing / count) each, on one utility writer
              relaunch to first picture: \(firstRead) (found: \(first != nil))
              read from the file: \(fromDisk) each, \(found) of \(reads) found
              read from memory: \(fromMemory) each
              memory: \(relaunched.usage.memoryBytes / 1024 / 1024) MB decoded held; process footprint rose \((peak - footprintBefore) / 1024 / 1024) MB at its peak
            """)
        #expect(found == reads)
        #expect(usage.diskBytes <= store.limits.diskBytes)
    }

    private func key(_ index: Int) -> ThumbnailKey {
        ThumbnailKey(source: "photos", photo: "photo-\(index)", contentVersion: "4032x3024", pixelSide: 88)
    }

    /// A smooth gradient with a little grain, which compresses about as a small photo does.
    private func photoLike(seed: UInt64) throws -> CGImage {
        let width = 88, height = 66
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                let grain = Int(state & 15) - 8
                let pixel = (y * width + x) * 4
                bytes[pixel] = UInt8(clamping: x * 2 + Int(seed) * 3 + grain)
                bytes[pixel + 1] = UInt8(clamping: y * 3 + grain)
                bytes[pixel + 2] = UInt8(clamping: 200 - x - y + grain)
            }
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}
