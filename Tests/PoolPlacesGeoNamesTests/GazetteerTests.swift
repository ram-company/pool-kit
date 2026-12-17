import Foundation
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolPlaces
@_spi(PoolCLI) @testable import PoolPlacesGeoNames
import PoolSources
import Testing

@Suite struct GazetteerTests {
    static func place(_ id: Int64, _ name: String, population: Int, _ latitude: Double, _ longitude: Double) -> Places.Place {
        Places.Place(
            id: id, name: name, names: [name], region: "Tbilisi", countryCode: "GE", country: "Georgia",
            population: population, coordinate: Coordinate(latitude: latitude, longitude: longitude),
        )
    }

    @Test func theCityWinsOverACloserVillageAndFarPlacesGetNothing() {
        let gazetteer = Places.Gazetteer(places: [
            Self.place(1, "Tbilisi", population: 1_049_498, 41.6941, 44.8337),
            Self.place(2, "Okrokana", population: 600, 41.7300, 44.8000),
        ])
        let centre = Coordinate(latitude: 41.7151, longitude: 44.8271)
        #expect(gazetteer.place(for: centre)?.name == "Tbilisi")
        let pass = Coordinate(latitude: 42.0, longitude: 44.6)
        #expect(gazetteer.place(for: pass) == nil)
    }

    @Test func thePlaceInstallFetchesTheReleaseArchiveAndKeepsItsErrors() async throws {
        let places = FileManager.default.temporaryDirectory.appending(path: "pool-places-\(UUID().uuidString)/Places")
        defer { try? FileManager.default.removeItem(at: places.deletingLastPathComponent()) }
        let canned = CannedDownloader([Places.archive: .body(Data(), status: 404)])
        await #expect(throws: PlacesError.downloadFailed("HTTP 404")) { try await Places.install(in: places, downloader: canned) }
        #expect(canned.requests.compactMap(\.url) == [Places.archive])
        canned.answer(Places.archive, with: .body(Data("not the archive".utf8)))
        await #expect(throws: PlacesError.downloadFailed("the archive failed verification")) { try await Places.install(in: places, downloader: canned) }
        canned.answer(Places.archive, with: .failure("The network connection was lost."))
        await #expect(throws: PlacesError.downloadFailed("The network connection was lost.")) { try await Places.install(in: places, downloader: canned) }
        canned.answer(Places.archive, with: .cancellation)
        await #expect(throws: PlacesError.cancelled) { try await Places.install(in: places, downloader: canned) }
        #expect(!Places.isInstalled(in: places))
    }
}

@Suite struct CountryNamesTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "pool-countries-\(UUID().uuidString)")

    /// A country asked about before the place files are installed is answered from the system's names alone, and the
    /// GeoNames names count once the files arrive.
    @Test func countryNamesAreReadAgainOnceThePlaceFilesArrive() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!Places.isCountry("Freedonia", places: directory))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "FD\tFDN\t999\tFD\tFreedonia\n".write(to: directory.appending(path: Places.countriesFile), atomically: true, encoding: .utf8)
        #expect(Places.isCountry("Freedonia", places: directory))
    }
}
