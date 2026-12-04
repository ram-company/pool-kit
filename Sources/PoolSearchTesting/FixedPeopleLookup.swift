@_spi(PoolCLI) public import PoolSearch

/// A people lookup for tests: the people it knows, by the name a query uses for them. A name it
/// does not know throws what `unknown` makes of it.
@_spi(PoolCLI) public struct FixedPeopleLookup<Failure: Error>: PeopleLookup {
    public let known: [String: PersonPhotos]
    let unknown: @Sendable (String) -> Failure

    public init(_ known: [String: PersonPhotos], unknown: @escaping @Sendable (String) -> Failure) {
        self.known = known
        self.unknown = unknown
    }

    public func people(named names: [String]) throws(Failure) -> [PersonPhotos] {
        try names.map { name throws(Failure) in
            guard let person = known[name] else { throw unknown(name) }
            return person
        }
    }
}

/// The name a `FixedPeopleLookup` was asked for and does not know.
@_spi(PoolCLI) public struct UnknownPerson: Error, Equatable {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}

extension FixedPeopleLookup where Failure == UnknownPerson {
    public init(_ known: [String: PersonPhotos]) {
        self.init(known, unknown: UnknownPerson.init(name:))
    }
}
