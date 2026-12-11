import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexPipeline
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolModels
import PoolSearch
@_spi(PoolCLI) import PoolSources
import Synchronization
import Testing

/// A library some of whose photos are on the device; the others load only with the network. It notes the order photos are read in.
private final class PartlyLocalSource: AssetSource {
    let id = "memory"
    let records: [PhotoRecord]
    let local: Set<String>
    let image: CGImage
    let read = Mutex<[String]>([])

    init(records: [PhotoRecord], local: Set<String>, image: CGImage) {
        self.records = records
        self.local = local
        self.image = image
    }

    var hasRemoteStore: Bool { true }
    var hasRemoteLane: Bool { true }
    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { records }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { image }

    func jobImage(for asset: PhotoRecord, side: CGFloat, network: Bool) async -> CGImage? {
        guard network || local.contains(asset.id) else { return nil }
        read.withLock { $0.append(asset.id) }
        return image
    }
}

/// The order a job that needs more than the thumbnail reads a library in.
struct JobOrderTests {
    /// Six years of 500 photos each, newest first; every third one is on the device.
    static let perYear = 500
    static let year = 365.0 * 86_400

    @Test func oldPhotosOnTheDeviceWaitForTheRecentOnesInICloud() async throws {
        let now = 10 * Self.year
        let records = (0..<6 * Self.perYear).map { n in
            record("p\(n)", date: now - (Double(n) + 0.5) * Self.year / Double(Self.perYear))
        }
        let local = Set(records.enumerated().filter { $0.offset.isMultiple(of: 3) }.map(\.element.id))
        let source = PartlyLocalSource(records: records, local: local, image: try image(red: 1, green: 0, blue: 0))
        let store = InMemoryIndexStore()
        _ = try store.sync(records, source: source.id)
        let indexer = Indexer(store: store, embedding: ColorBackend(), text: FixedTextReader(text: "text"), places: FixedPlaceNames(places: []))

        let summary = try await indexer.readText(source: source, query: PhotoQuery(), width: 1)
        #expect((summary.read, summary.unreadable) == (3_000, 0))
        let order = source.read.withLock { $0 }
        #expect(order.count == 3_000 && Set(order).count == 3_000)
        let lastYear = Set(records.prefix(Self.perYear).map(\.id))
        // Of the first thousand photos read, every one of the last twelve months' five hundred: with the device's
        // photos first across the whole library it was the 167 of them that are on the device.
        #expect(order.prefix(1_000).count { lastYear.contains($0) } == 500)
        // A run of a thousand is read whole before anything older, its photos on the device first.
        #expect(Set(order.prefix(1_000)) == Set(records.prefix(1_000).map(\.id)))
        #expect(order.prefix(334).allSatisfy(local.contains))
        #expect(!order[334..<1_000].contains(where: local.contains))
    }

    @Test func aJobThatDownloadsNothingReadsTheDevicesPhotosNewestFirstInOneRun() async throws {
        let records = (0..<1_500).map { record("p\($0)", date: Double(10_000 - $0)) }
        let local = Set(records.enumerated().filter { $0.offset.isMultiple(of: 3) }.map(\.element.id))
        let source = PartlyLocalSource(records: records, local: local, image: try image(red: 1, green: 0, blue: 0))
        let store = InMemoryIndexStore()
        _ = try store.sync(records, source: source.id)
        let indexer = Indexer(store: store, embedding: ColorBackend(), text: FixedTextReader(text: "text"), places: FixedPlaceNames(places: []))
        let summary = try await indexer.readText(source: source, query: PhotoQuery(), width: 1, network: false)
        #expect((summary.read, summary.unreadable) == (500, 1_000))
        #expect(source.read.withLock { $0 } == records.filter { local.contains($0.id) }.map(\.id))
    }
}
