public import PoolSources

/// What a search text can name in an index, read in one snapshot: the places that have photos, the auto albums that
/// have photos, and how much is still unread, so a reading that would hide unread photos is only suggested.
@_spi(PoolCLI) public struct QueryNames: Sendable, Hashable {
    /// A place with photos, with every name it goes by.
    public struct Place: Sendable, Hashable {
        public var name: String
        public var region: String?
        public var country: String?
        public var coordinate: Coordinate
        /// Every name it, its region and its country go by, folded as `Places.key` folds them; another place may share any of them.
        public var keys: Set<String>

        public init(name: String, region: String?, country: String?, coordinate: Coordinate, keys: Set<String>) {
            self.name = name
            self.region = region
            self.country = country
            self.coordinate = coordinate
            self.keys = keys
        }
    }

    public var places: [Place]
    /// Located photos whose place has not been read yet.
    public var unplacedPhotos: Int
    /// Auto albums with photos in them.
    public var categories: Set<String>
    /// Stills whose text has not been read yet.
    public var unreadTextPhotos: Int

    public init(places: [Place] = [], unplacedPhotos: Int = 0, categories: Set<String> = [], unreadTextPhotos: Int = 0) {
        self.places = places
        self.unplacedPhotos = unplacedPhotos
        self.categories = categories
        self.unreadTextPhotos = unreadTextPhotos
    }
}

/// What a search text can name in an index. Not used by a pass.
@_spi(PoolCLI) public protocol QueryNameIndex<Failure>: Sendable {
    associatedtype Failure: Error
    func queryNames() throws(Failure) -> QueryNames
}
