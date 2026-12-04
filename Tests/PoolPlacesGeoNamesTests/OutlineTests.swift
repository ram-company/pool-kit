import Foundation
@_spi(PoolCLI) import PoolPlaces
@_spi(PoolCLI) @testable import PoolPlacesGeoNames
@_spi(PoolCLI) import PoolSearch
import PoolSources
import Testing

@Suite struct OutlineTests {
    /// One square "Old Town" (a district in GE) from 41.0,44.0 to 41.1,44.1, packed like the bundle.
    private func bundle() throws -> PlaceOutlines {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-outlines-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var geometry = Data()
        func varint(_ value: Int) {
            var n = UInt64(bitPattern: Int64((value << 1) ^ (value >> 63)))
            while n >= 0x80 {
                geometry.append(UInt8(n & 0x7f) | 0x80)
                n >>= 7
            }
            geometry.append(UInt8(n))
        }
        let corners = [(440_000, 410_000), (441_000, 410_000), (441_000, 411_000), (440_000, 411_000)]
        varint(1); varint(1); varint(corners.count)
        var previous = (0, 0)
        for corner in corners {
            varint(corner.0 - previous.0); varint(corner.1 - previous.1)
            previous = corner
        }
        var areas = Data()
        for value in [UInt32(0), UInt32(geometry.count)] { withUnsafeBytes(of: value.littleEndian) { areas.append(contentsOf: $0) } }
        for value in [Float(44.0), 41.0, 44.1, 41.1] { withUnsafeBytes(of: value.bitPattern.littleEndian) { areas.append(contentsOf: $0) } }
        for value in [UInt32(611_717), UInt32(994)] { withUnsafeBytes(of: value.littleEndian) { areas.append(contentsOf: $0) } }
        areas.append(1)
        areas.append(contentsOf: Array("GE".utf8))
        try areas.write(to: folder.appending(path: "areas.bin"))
        try geometry.write(to: folder.appending(path: "geometry.bin"))
        try Data("altstadt\t0\nold town\t0\nстарыи город\t0\n".utf8).write(to: folder.appending(path: "names.tsv"))
        return try PlaceOutlines(folder: folder)
    }

    @Test func aNameInAnyLanguageFindsTheOutlineAndItsPolygon() throws {
        let outlines = try bundle()
        let found = try #require(outlines.outlines(named: "Старый Город").first)
        #expect(found.kind == .district)
        #expect(found.countryCode == "GE")
        #expect(found.geonameID == 611_717)
        #expect(found.areas.first?.match(Coordinate(latitude: 41.05, longitude: 44.05)) != nil)
        #expect(found.areas.first?.match(Coordinate(latitude: 41.2, longitude: 44.05)) == nil)
        #expect(outlines.outlines(named: "New Town").isEmpty)
    }

    @Test func placesWithAnOutlineFilterByItAndCountriesKeepTheNameMatch() throws {
        var query = PhotoQuery()
        // Country names are cached beside the place files: a folder of this test's own.
        let places = FileManager.default.temporaryDirectory.appending(path: "pool-places-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: places) }
        PlaceOutlines.apply(["Old Town", "Georgia", "Nowhere", "Old Town, Georgia"], to: &query, outlines: try bundle(), places: places)
        // A name with an outline is only a candidate until the index settles it; a "Town, Country" form never is one.
        #expect(query.placeCandidates["Old Town"]?.count == 1)
        #expect(query.places == ["Georgia", "Nowhere", "Old Town, Georgia"])
        query.resolution.placeAreas = query.placeCandidates["Old Town"]?.flatMap(\.self) ?? []
        func record(_ latitude: Double) -> PhotoRecord {
            PhotoRecord(
                id: "x", source: "a", contentSignature: "1", creationDate: nil, modificationDate: nil,
                location: Coordinate(latitude: latitude, longitude: 44.05),
                kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 1, pixelHeight: 1, duration: .zero,
            )
        }
        #expect(query.containsRegion(record(41.05)))
        #expect(!query.containsRegion(record(41.2)))
    }
}
