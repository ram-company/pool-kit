import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolPeopleTesting
@_spi(PoolCLI) import PoolPlacesTesting
import PoolSources

func record(_ id: String, source: String = "a", date: Date? = Date(timeIntervalSince1970: 1_000)) -> PhotoRecord {
    PhotoRecord(
        id: id, source: source, contentSignature: "1", creationDate: date, modificationDate: date, location: nil,
        kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 10, pixelHeight: 10, duration: .zero,
    )
}

func temporaryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "pool-\(name)-\(UUID().uuidString)")
}

extension PhotoStore {
    /// An index with nobody named, no countries, no categories ahead of the photos, and Photos as the creator source.
    convenience init(url: URL, signature: String, readOnly: Bool = false) throws(IndexError) {
        try self.init(
            url: url, signature: signature, people: InMemoryPeopleStore(), countries: FixedPlaceLookup([]), categoryNames: [],
            creatorSource: "photos", readOnly: readOnly)
    }

    /// Each id's row, for writing vectors and labels to photos synced by id.
    func rowIDs() throws -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: try pendingEmbeddings(after: nil, limit: 1_000).map { ($0.record.id, $0.rowID) })
    }
}
