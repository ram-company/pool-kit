import Foundation
public import PoolSources

/// Place names for located photos: what a place is, how names compare and which names are a
/// country's. Where the places come from is an implementation's (`PoolPlacesGeoNames`).
public enum Places: Sendable {
    @_spi(PoolCLI) public struct Place: Sendable, Hashable {
        public var id: Int64
        public var name: String
        /// Every name the place goes by, in any language or script.
        public var names: [String]
        public var region: String?
        public var countryCode: String
        public var country: String?
        public var population: Int
        public var coordinate: Coordinate

        public init(
            id: Int64, name: String, names: [String], region: String?, countryCode: String, country: String?,
            population: Int, coordinate: Coordinate,
        ) {
            self.id = id
            self.name = name
            self.names = names
            self.region = region
            self.countryCode = countryCode
            self.country = country
            self.population = population
            self.coordinate = coordinate
        }

        /// "Tbilisi, Georgia".
        public var label: String { [name, country ?? countryCode].joined(separator: ", ") }
    }

    /// How names compare: any case, accents and dotless i ignored ("Kadıköy" is "kadikoy").
    @_spi(PoolCLI) public static func key(_ name: String) -> String {
        name.replacingOccurrences(of: "ı", with: "i")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A country's name in every language the system knows ("Грузия", "Gürcistan"), offline.
    @_spi(PoolCLI) public static func countryNames(_ code: String) -> Set<String> {
        Set(languages.compactMap { $0.localizedString(forRegionCode: code) })
    }

    private static let languages = Set(Locale.availableIdentifiers.map { Locale(identifier: $0).language.languageCode?.identifier ?? $0 })
        .map { Locale(identifier: $0) }

    /// Whether `name` is a two-letter country code ("GE", "tr").
    @_spi(PoolCLI) public static func isCountryCode(_ name: String) -> Bool {
        name.count == 2 && Locale.Region(name.uppercased()).isISORegion
    }
}

/// The place a located photo was taken in, if any.
@_spi(PoolCLI) public protocol PlaceLookup: Sendable {
    func place(for point: Coordinate) -> Places.Place?
}

/// Whether a name is a country's, by its code or its name in any language.
@_spi(PoolCLI) public protocol CountryLookup: Sendable {
    func isCountry(_ name: String) -> Bool
}
