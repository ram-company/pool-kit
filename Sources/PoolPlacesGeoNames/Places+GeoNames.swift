public import Foundation
public import PoolDownloads
@_spi(PoolCLI) public import PoolPlaces
public import PoolSources
import Synchronization

/// Place names and outlines for located photos, offline: GeoNames places of 500 people or more
/// with their names in other languages, and the real outlines of cities, districts and regions.
/// Nothing is installed until someone asks for it.
extension Places {
    public static let folderName = "Places"

    /// One archive on a GitHub release: the GeoNames files, the outlines and their notice.
    public static let version = "2026.11"
    public static let megabytes = 47
    static let archive = URL(string: "https://github.com/ram-company/pool-kit/releases/download/places-\(version)/pool-places-\(version).tar.xz")!
    static let archiveSHA256 = "409126b53a3e877e9aa2261746599f12425a6e1045d567ebbe1a0bd8aaec1036"

    public static let credit = "Place outlines © OpenStreetMap contributors (ODbL), via Overture Maps Foundation; includes geoBoundaries, Esri Community Maps and LINZ data (CC BY 4.0). Place names © GeoNames (CC BY 4.0)."

    /// What the archive unpacks, and what the install and the country lookup write beside it.
    static let citiesFile = "cities500.txt"
    static let regionsFile = "admin1CodesASCII.txt"
    static let countriesFile = "countryInfo.txt"
    static let noticeFile = "NOTICE.txt"
    /// Version 3: a version 2 list made before the place files were installed lacks GeoNames' names.
    static let countryNamesFile = "country-names-3.txt"
    static let retiredCountryNamesFile = "country-names-2.txt"
    public static let markerPrefix = ".installed-"
    public static let files = [citiesFile, regionsFile, countriesFile, noticeFile, countryNamesFile]

    private static func marker(in directory: URL) -> URL { directory.appending(path: markerPrefix + version) }

    /// Whether the place files are installed in `directory`.
    public static func isInstalled(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: marker(in: directory).path)
    }

    /// Downloads the archive into `directory`, checks it and unpacks it. `archive` points at another
    /// copy: a file on this device is trusted as it is; one fetched over the network needs its `sha256`.
    public static func install(
        in directory: URL, archive override: URL? = nil, sha256: String? = nil, downloader: some Downloader,
    ) async throws(PlacesError) {
        let expected = override == nil ? archiveSHA256 : sha256?.lowercased()
        if let override, !override.isFileURL, expected == nil { throw .unverifiedArchive }
        let fileManager = FileManager.default
        do { try fileManager.createDirectory(at: directory, withIntermediateDirectories: true) } catch { throw .downloadFailed(error.localizedDescription) }
        let downloaded: URL
        // Only a copy this install downloaded is removed, never a file `archive` names.
        var temporary: URL?
        defer { if let temporary { try? fileManager.removeItem(at: temporary) } }
        if let override, override.isFileURL {
            downloaded = override
        } else {
            let (file, status): (URL, Int?)
            do throws(DownloadError) { (file, status) = try await downloader.download(from: override ?? archive) } catch { throw PlacesError(error) }
            temporary = file
            if let status, !(200..<300).contains(status) { throw .downloadFailed("HTTP \(status)") }
            downloaded = file
        }
        if let expected {
            let hash: String
            do throws(DownloadError) { hash = try Checksum.sha256(of: downloaded) } catch { throw PlacesError(error) }
            guard hash == expected else { throw .downloadFailed("the archive failed verification") }
        }
        do throws(PlaceArchive.Failure) {
            try PlaceArchive.unpack(downloaded, into: directory)
        } catch {
            throw error == .cancelled ? .cancelled : .downloadFailed("the archive could not be unpacked")
        }
        do { try Data().write(to: marker(in: directory)) } catch { throw .downloadFailed(error.localizedDescription) }
    }

    /// The places in a one-degree grid for fast lookups.
    @_spi(PoolCLI) public struct Gazetteer: PlaceLookup {
        let places: [Place]
        private let grid: [Cell: [Int]]

        struct Cell: Hashable {
            let latitude: Int, longitude: Int
            init(_ coordinate: Coordinate) {
                latitude = Int(coordinate.latitude.rounded(.down))
                longitude = Int(coordinate.longitude.rounded(.down))
            }
            init(latitude: Int, longitude: Int) { self.latitude = latitude; self.longitude = longitude }
        }

        /// Places far from any town get nothing rather than a guess.
        static let nearestLimit = 25_000.0

        init(places: [Place]) {
            self.places = places
            var grid = [Cell: [Int]]()
            for (index, place) in places.enumerated() { grid[Cell(place.coordinate), default: []].append(index) }
            self.grid = grid
        }

        /// The most populous place whose reach covers the point; else the nearest within 25 km.
        /// The nearest point alone puts central Tbilisi in a village 2.4 km away.
        public func place(for point: Coordinate) -> Place? {
            let cell = Cell(point)
            var covering: (place: Place, population: Int)?
            var nearest: (place: Place, meters: Double)?
            for latitude in cell.latitude - 1...cell.latitude + 1 {
                for longitude in cell.longitude - 1...cell.longitude + 1 {
                    for index in grid[Cell(latitude: latitude, longitude: longitude)] ?? [] {
                        let place = places[index]
                        let meters = point.distance(to: place.coordinate)
                        if meters <= place.reach, place.population > (covering?.population ?? -1) { covering = (place, place.population) }
                        if meters < (nearest?.meters ?? Self.nearestLimit) { nearest = (place, meters) }
                    }
                }
            }
            return covering?.place ?? nearest?.place
        }
    }

    @_spi(PoolCLI) public static func load(from directory: URL) throws(PlacesError) -> Gazetteer {
        do {
            var regions = [String: String]()
            for line in try String(contentsOf: directory.appending(path: regionsFile), encoding: .utf8).split(whereSeparator: \.isNewline) {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                if fields.count > 1 { regions[String(fields[0])] = String(fields[1]) }
            }
            var countries = [String: String]()
            for line in try String(contentsOf: directory.appending(path: countriesFile), encoding: .utf8).split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                if fields.count > 4 { countries[String(fields[0])] = String(fields[4]) }
            }
            var places = [Place]()
            places.reserveCapacity(240_000)
            for line in try String(contentsOf: directory.appending(path: citiesFile), encoding: .utf8).split(whereSeparator: \.isNewline) {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count > 14, let id = Int64(fields[0]), let latitude = Double(fields[4]), let longitude = Double(fields[5]) else { continue }
                let code = String(fields[8])
                let alternates = fields[3].split(separator: ",").map(String.init).filter { !$0.hasPrefix("http") }
                places.append(Place(
                    id: id, name: String(fields[1]), names: [String(fields[1]), String(fields[2])] + alternates,
                    region: regions["\(code).\(fields[10])"], countryCode: code, country: countries[code],
                    population: Int(fields[14]) ?? 0, coordinate: Coordinate(latitude: latitude, longitude: longitude),
                ))
            }
            return Gazetteer(places: places)
        } catch {
            throw .failed("Could not read the place names in \(directory.path): \(error.localizedDescription)")
        }
    }

    /// Countries by the names the place files in `directory` and the system give them.
    @_spi(PoolCLI) public struct Countries: CountryLookup {
        public let directory: URL

        public init(directory: URL) { self.directory = directory }

        public func isCountry(_ name: String) -> Bool { Places.isCountry(name, places: directory) }
    }

    /// A two-letter country code, or a country's name in any language the system knows ("Georgia",
    /// "Грузия") or as GeoNames writes it ("Turkey", where macOS says "Türkiye"): these match by
    /// country, since the outlines hold no countries and a town may share the name.
    @_spi(PoolCLI) public static func isCountry(_ name: String, places directory: URL) -> Bool {
        isCountryCode(name) || countryKeys(in: directory).contains(key(name))
    }

    /// Every country's name in every language the system knows, folded: built once (a second or two)
    /// and kept beside the place files in `directory`, once they are there to build it from.
    private static func countryKeys(in directory: URL) -> Set<String> {
        let file = directory.appending(path: countryNamesFile)
        if let text = try? String(contentsOf: file, encoding: .utf8) { return Set(text.split(separator: "\n").map(String.init)) }
        let geoNames = try? String(contentsOf: directory.appending(path: countriesFile), encoding: .utf8)
        if geoNames == nil, let built = withoutGeoNames.withLock({ $0[directory.path] }) { return built }
        let codes = Locale.Region.isoRegions.filter { $0.subRegions.isEmpty }.map(\.identifier).filter { $0.count == 2 }
        var keys = Set<String>()
        // The names `pool places` prints come from GeoNames, so every one of them must be accepted.
        for line in (geoNames ?? "").split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            if fields.count > 4 { keys.insert(key(String(fields[4]))) }
        }
        for code in codes {
            for name in countryNames(code) { keys.insert(key(name)) }
        }
        // Without the GeoNames names the list is incomplete: kept, it would stay so after the install.
        if geoNames != nil {
            try? keys.sorted().joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: directory.appending(path: retiredCountryNamesFile))
            withoutGeoNames.withLock { $0[directory.path] = nil }
        } else {
            withoutGeoNames.withLock { $0[directory.path] = keys }
        }
        return keys
    }

    /// The lists built before the place files arrived, by folder, so a process builds each once.
    private static let withoutGeoNames = Mutex<[String: Set<String>]>([:])
}

extension Places.Place {
    /// How far the place reaches: a village about 1.5 km, Tbilisi about 12 km, Istanbul about 41 km.
    var reach: Double { 1500 + 10 * Double(population).squareRoot() }
}
