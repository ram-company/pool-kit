public import Foundation
@_spi(PoolCLI) public import PoolPlaces
public import PoolSearch
import PoolSources

/// Real outlines of cities, districts and regions, offline, so a place filter on "Tbilisi" means inside
/// Tbilisi rather than near its centre. Three files, read in place:
/// - `areas.bin`: one 35-byte record per area (geometry offset and length, bounds, GeoNames and
///   Wikidata ids, kind, country code), little endian;
/// - `geometry.bin`: per area, polygons of rings as zigzag varint deltas on a 1e-4° grid, closing
///   point implied;
/// - `names.tsv`: folded name, tab, comma-separated area numbers, sorted by name.
@_spi(PoolCLI) public struct PlaceOutlines: PlaceOutlining {
    public typealias Kind = PlaceOutline.Kind
    public typealias Outline = PlaceOutline

    private let areas: Data
    private let geometry: Data
    private let names: [Substring.UTF8View.SubSequence]
    private let namesText: String

    private static let recordSize = 35
    private static let grid = 1e-4

    /// The folder inside the place files, and the files in it.
    public static let folderName = "outlines"
    static let areasFile = "areas.bin"
    static let geometryFile = "geometry.bin"
    static let namesFile = "names.tsv"
    public static let files = [areasFile, geometryFile, namesFile]

    /// The outlines in the first of `folders` that holds them; nil when none does.
    public static func load(from folders: [URL]) -> PlaceOutlines? {
        for folder in folders {
            if let outlines = try? PlaceOutlines(folder: folder) { return outlines }
        }
        return nil
    }

    /// The outline folder inside the place files in `directory`.
    public static func folder(inPlaces directory: URL) -> URL {
        directory.appending(path: folderName)
    }

    init(folder: URL) throws {
        areas = try Data(contentsOf: folder.appending(path: Self.areasFile), options: .alwaysMapped)
        geometry = try Data(contentsOf: folder.appending(path: Self.geometryFile), options: .alwaysMapped)
        namesText = try String(contentsOf: folder.appending(path: Self.namesFile), encoding: .utf8)
        names = namesText.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
    }

    /// Place names with an outline in the bundle become `PhotoQuery.placeCandidates` (`SearchIndex.settled`
    /// settles each against the index). Countries, "Town, Region" forms and names without an outline
    /// keep the name match against each photo's place, region and country.
    /// Country names are cached beside the place files in `places`.
    public static func apply(_ names: [String], to query: inout PhotoQuery, outlines: PlaceOutlines?, places: URL) {
        for name in names {
            let found = Places.isCountry(name, places: places) || name.contains(",") ? [] : outlines?.outlines(named: name) ?? []
            if found.isEmpty {
                query.places.insert(name)
            } else {
                query.placeCandidates[name] = found.map(\.areas)
            }
        }
    }

    /// Every area going by this name in any language, smallest kind first.
    public func outlines(named name: String) -> [Outline] {
        let key = Array(Places.key(name).utf8)
        var low = 0, high = names.count
        while low < high {
            let middle = (low + high) / 2
            if Self.key(of: names[middle]).lexicographicallyPrecedes(key) { low = middle + 1 } else { high = middle }
        }
        guard low < names.count, Self.key(of: names[low]).elementsEqual(key) else { return [] }
        let line = names[low]
        guard let tab = line.firstIndex(of: UInt8(ascii: "\t")) else { return [] }
        let numbers = String(decoding: line[line.index(after: tab)...], as: UTF8.self).split(separator: ",").compactMap { Int($0) }
        return numbers.compactMap(outline(at:)).sorted { $0.kind.rawValue < $1.kind.rawValue }
    }

    private static func key(of line: Substring.UTF8View.SubSequence) -> Substring.UTF8View.SubSequence {
        line.firstIndex(of: UInt8(ascii: "\t")).map { line[..<$0] } ?? line
    }

    private func outline(at index: Int) -> Outline? {
        let start = index * Self.recordSize
        guard index >= 0, start + Self.recordSize <= areas.count else { return nil }
        func uint32(_ offset: Int) -> Int {
            areas.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: start + offset, as: UInt32.self))) }
        }
        let offset = uint32(0), length = uint32(4)
        guard let kind = Kind(rawValue: areas[areas.startIndex + start + 32]), offset + length <= geometry.count else { return nil }
        let country = String(decoding: areas[(areas.startIndex + start + 33)..<(areas.startIndex + start + 35)], as: UTF8.self)
        let polygons = Self.decode(geometry[(geometry.startIndex + offset)..<(geometry.startIndex + offset + length)])
        return Outline(
            kind: kind, countryCode: country, geonameID: uint32(24),
            // Outer rings only: holes in administrative areas are rare enclaves.
            areas: polygons.compactMap { $0.first.map { Area(shape: .polygon($0)) } },
        )
    }

    static func decode(_ data: Data) -> [[[Coordinate]]] {
        var position = data.startIndex
        func varint() -> Int {
            var value: UInt64 = 0, shift: UInt64 = 0
            while position < data.endIndex {
                let byte = data[position]
                position += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { break }
                shift += 7
            }
            return Int(Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1))
        }
        // A count from a damaged file is bounded by the bytes left, so it can neither trap nor allocate wildly.
        func count() -> Int {
            let value = varint()
            return value >= 0 && value <= data.endIndex - position ? value : 0
        }
        var polygons = [[[Coordinate]]]()
        for _ in 0..<count() {
            var rings = [[Coordinate]]()
            for _ in 0..<count() {
                let points = count()
                var x = 0, y = 0
                var ring = [Coordinate]()
                ring.reserveCapacity(points)
                for _ in 0..<points {
                    x &+= varint()
                    y &+= varint()
                    ring.append(Coordinate(latitude: Double(y) * grid, longitude: Double(x) * grid))
                }
                rings.append(ring)
            }
            polygons.append(rings)
        }
        return polygons
    }
}
