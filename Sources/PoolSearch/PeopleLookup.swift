/// Who the people a query names are, worked out by the host's people code before the query
/// reaches the index. The rows it gives are those of the index the query then runs on.
@_spi(PoolCLI) public protocol PeopleLookup<Failure>: Sendable {
    associatedtype Failure: Error

    /// The person each name means (an id, a name in any case, or `me`), in the order given. A name
    /// nobody goes by throws.
    func people(named names: [String]) throws(Failure) -> [PersonPhotos]
}

@_spi(PoolCLI) extension PeopleLookup {
    /// `query` with the photos and faces of the people it names; as it is when it names nobody.
    public func resolving(_ query: PhotoQuery) throws(Failure) -> PhotoQuery {
        guard !query.people.isEmpty else { return query }
        var query = query
        let names = query.people.sorted()
        let named = try people(named: names)
        query.resolution.resolvedFilters = query.resolution.resolvedFilters.filter { $0.filter != .person } + zip(names, named).map { ResolvedFilter(filter: .person, asked: $0, means: [$1.person.name], ids: [$1.person.id]) }
        // "Any of them" is one list of photos, the union of theirs.
        query.resolution.personRows = query.peopleMatch == .any ? [Array(Set(named.flatMap(\.photoRows))).sorted()] : named.map(\.photoRows)
        query.resolution.personFaces = named.flatMap(\.faces)
        return query
    }
}

/// Someone as every document names them: the id commands take, and the name they go by.
@_spi(PoolCLI) public struct PersonRef: Sendable, Hashable, Codable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A person and what is theirs in the index, by row.
@_spi(PoolCLI) public struct PersonPhotos: Sendable, Hashable {
    public var person: PersonRef
    /// Rows of the photos this person is in.
    public var photoRows: [Int64]
    /// Rows of the faces that are this person.
    public var faces: [Int64]

    public init(person: PersonRef, photoRows: [Int64], faces: [Int64]) {
        self.person = person
        self.photoRows = photoRows
        self.faces = faces
    }
}
