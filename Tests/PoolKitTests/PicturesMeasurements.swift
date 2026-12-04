import CoreGraphics
import Darwin
import Foundation
import PoolKit
import PoolThumbnailsFile
import Testing

/// Time to a grid's first and sharp picture, disk and memory, through `PhotoIndex` over synthetic photos.
/// Off unless `POOL_PICTURES_MEASURE` names the photo counts, as `10000,100000`; it prints what it measured.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["POOL_PICTURES_MEASURE"] != nil))
struct PicturesMeasurements {
    @available(macOS 26, iOS 26, visionOS 26, *)
    @Test func measure() async throws {
        let counts = (ProcessInfo.processInfo.environment["POOL_PICTURES_MEASURE"] ?? "").split(separator: ",").compactMap { Int($0) }
        for count in counts { try await measure(count: count) }
    }

    @available(macOS 26, iOS 26, visionOS 26, *)
    private func measure(count: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pictures-measure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = SyntheticSource(count: count)
        let store = FileThumbnailStore.shared(directory: directory.appending(path: "Thumbnails"))
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = source
        config.thumbnails = store
        let photos = PhotoIndex(config: config)
        let grid = CGSize(width: 88, height: 88)
        let before = footprint()
        var peak = before

        // A first visit: every photo comes from its source, and its thumbnail is kept.
        let firstVisit = ContinuousClock.now
        for (index, photo) in source.records.enumerated() {
            _ = try await photos.thumbnail(for: photo, fitting: grid)
            if index % 32 == 31 { await store.flush() }
            if index % 1000 == 0 { peak = max(peak, footprint()) }
        }
        await store.flush()
        let visiting = ContinuousClock.now - firstVisit
        let usage = store.usage

        // A second visit after memory is let go, as after a relaunch: what the store kept comes from the file.
        photos.memoryPolicy = .minimal
        photos.memoryPolicy = .normal
        let sample = stride(from: 0, to: count, by: Swift.max(1, count / 2000)).map { source.records[$0] }
        var firstStep = Duration.zero, sharpStep = Duration.zero, degraded = 0
        for photo in sample {
            let start = ContinuousClock.now
            var first: Duration?
            for try await step in photos.images(for: photo, fitting: CGSize(width: 300, height: 300)) {
                if first == nil {
                    first = ContinuousClock.now - start
                    if step.isDegraded { degraded += 1 }
                }
            }
            firstStep += first ?? .zero
            sharpStep += ContinuousClock.now - start
        }
        peak = max(peak, footprint())

        print("""
            pictures through PhotoIndex, \(count) photos (synthetic 400 x 300, debug build)
              first visit, from the source: \(visiting) in all, \(visiting / count) each
              thumbnail file: \(usage.diskBytes / 1024 / 1024) MB for \(usage.storedCount) photos
              second visit at 300 px, \(sample.count) photos: first step \(firstStep / sample.count), sharp \(sharpStep / sample.count); \(degraded) began with the stored thumbnail
              memory: process footprint rose \((peak - before) / 1024 / 1024) MB at its peak
            """)
        #expect(usage.storedCount > 0)
    }

    private func footprint() -> Int {
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}

/// Photos whose pictures are drawn on demand: a gradient with grain, as small photos compress.
final class SyntheticSource: AssetSource {
    let id = "photos"
    let records: [PhotoRecord]
    private let pictures: [CGImage]

    init(count: Int) {
        records = (0..<count).map { index in
            PhotoRecord(
                id: "photo-\(index)", source: "photos", contentSignature: "400x300", creationDate: nil, modificationDate: nil, location: nil,
                kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 400, pixelHeight: 300, duration: .zero)
        }
        pictures = (0..<16).compactMap { Self.picture(seed: UInt64($0)) }
    }

    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { records }

    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        guard let number = Int(asset.id.dropFirst("photo-".count)) else { throw .missing }
        return pictures[number % pictures.count]
    }

    private static func picture(seed: UInt64) -> CGImage? {
        let width = 400, height = 300
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                let grain = Int(state & 15) - 8, pixel = (y * width + x) * 4
                bytes[pixel] = UInt8(clamping: x / 2 + Int(seed) * 9 + grain)
                bytes[pixel + 1] = UInt8(clamping: y * 3 / 4 + grain)
                bytes[pixel + 2] = UInt8(clamping: 220 - x / 3 - y / 3 + grain)
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)
    }
}
