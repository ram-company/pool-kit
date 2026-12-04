/// A place and how many photos it holds.
@_spi(PoolCLI) public struct PlaceSummary: Sendable, Hashable, Codable {
    public var id: Int64
    public var name: String
    public var region: String?
    public var country: String?
    public var count: Int
    public var latitude: Double
    public var longitude: Double

    enum CodingKeys: String, CodingKey { case id, name, region, country, count = "photos", latitude, longitude }

    public init(id: Int64, name: String, region: String?, country: String?, count: Int, latitude: Double, longitude: Double) {
        self.id = id
        self.name = name
        self.region = region
        self.country = country
        self.count = count
        self.latitude = latitude
        self.longitude = longitude
    }
}
