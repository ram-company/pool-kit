public import PoolSearch

/// The real outline of a city, district or region, so a place filter on "Tbilisi" means inside Tbilisi rather
/// than near its centre.
@_spi(PoolCLI) public struct PlaceOutline: Sendable {
    public enum Kind: UInt8, Sendable, Encodable { case city, district, region, country }

    public let kind: Kind
    public let countryCode: String
    public let geonameID: Int
    public let areas: [Area]

    public init(kind: Kind, countryCode: String, geonameID: Int, areas: [Area]) {
        self.kind = kind
        self.countryCode = countryCode
        self.geonameID = geonameID
        self.areas = areas
    }
}

/// Every outline going by a name in any language, smallest kind first.
@_spi(PoolCLI) public protocol PlaceOutlining: Sendable {
    func outlines(named name: String) -> [PlaceOutline]
}
