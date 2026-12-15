import Foundation
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
@_spi(PoolCLI) import PoolPlacesTesting
import Testing

struct StoreAdapterTests {
    /// The facade's search reads the standard index by row: the adapter between them passes the scan on.
    @Test func theStandardIndexIsScannedByRowThroughTheFacadesAdapter() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-adapter-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PhotoStore(
            url: directory.appending(path: PhotoStore.fileName), signature: "test", people: InMemoryPeopleStore(), countries: FixedPlaceLookup([]),
            categoryNames: [], creatorSource: "photos")
        #expect(try StoreAdapter(store: store).scanningRows(PhotoQuery()) { _ in true } == true)
    }
}
