@_spi(PoolCLI) public import PoolPlaces
public import PoolSources

/// A lookup over a few places: the nearest one within `meters`, else nothing. Countries are the
/// codes and names of the places' own countries.
@_spi(PoolCLI) public struct FixedPlaceLookup: PlaceLookup, CountryLookup {
    public let places: [Places.Place]
    public let meters: Double

    public init(_ places: [Places.Place], within meters: Double = 25_000) {
        self.places = places
        self.meters = meters
    }

    public func place(for point: Coordinate) -> Places.Place? {
        places
            .map { (place: $0, meters: point.distance(to: $0.coordinate)) }
            .filter { $0.meters <= meters }
            .min { $0.meters < $1.meters }?.place
    }

    public func isCountry(_ name: String) -> Bool {
        let key = Places.key(name)
        return places.contains { Places.key($0.countryCode) == key || $0.country.map(Places.key) == key }
    }
}
