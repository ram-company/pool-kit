public import Foundation
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) public import PoolSearch
import PoolPlaces
@_spi(PoolCLI) import PoolSearchGrammar
import PoolSources
@_spi(PoolCLI) import PoolPeople
import Synchronization

extension PhotoIndex {
    /// What `text` may mean in this index: dates, the places it has photos of, its auto albums, media kinds and the
    /// rest, each a candidate tied to the words it was read from. Nothing is applied: show the candidates, let the
    /// person choose, and search `query(accepting:)` of the ones chosen. Only English dates, places and media kinds
    /// can come back certain, and only when the index has read what they filter by. With `PoolConfig.faces` set, the
    /// people `people()` lists are read out of the text too, except by a name several of them share, as suggestions whose `PhotoQuery.people` search finds;
    /// without it a person is never searchable. Relative dates are read once, against `context`, so a query keeps
    /// them across pages. The text is read as typed, byte for byte.
    @concurrent public func interpret(_ text: String, in context: InterpretationContext = .current()) async throws(PhotoIndexError) -> Interpretation {
        // Read before anything they stamp, so a change meanwhile leaves the stamp behind, never the names.
        let (revision, generation) = (writer.revision, installation.generation)
        let (interpreter, names) = try await readNames()
        guard config.faces != nil else { return interpreter.interpret(text, in: context).limited(to: names, searchesPeople: false) }
        // Edits to people move the record's revision and no pass, so it is part of the stamp.
        let stamp = (revision, generation, try Self.record(config.people).revision)
        if let cached = peopleInterpreter.withLock({ $0 }), cached.read == stamp {
            return cached.interpreter.interpret(text, in: context).limited(to: names, searchesPeople: true)
        }
        var vocabulary = QueryVocabulary(names)
        let named = try await people().compactMap { person in person.name.map { (id: person.id, name: $0) } }
        // A name several people share would pick one of them silently, so it names nobody.
        let owners = Dictionary(grouping: named) { PeopleRecord.key($0.name) }
        vocabulary.people = named.filter { owners[PeopleRecord.key($0.name)]?.count == 1 }.map { QueryVocabulary.Person(id: $0.id, aliases: [$0.name]) }
        let withPeople = QueryInterpreter(vocabulary: vocabulary)
        peopleInterpreter.withLock { $0 = (stamp, withPeople) }
        return withPeople.interpret(text, in: context).limited(to: names, searchesPeople: true)
    }
}

extension Interpretation {
    /// The reading with only what a host can run offered as already chosen: what `limitedToMeasuredRules` leaves, and of
    /// that only what `names` says the index has read for every photo. Without `searchesPeople`, people are suggestions too.
    @_spi(PoolCLI) public func limited(to names: QueryNames, searchesPeople: Bool) -> Interpretation {
        suggesting { c in
            switch c.payload {
            case .person where !searchesPeople: .notSearchable
            case .place where names.unplacedPhotos > 0: .incompleteIndex
            case .textInPhoto where names.unreadTextPhotos > 0: .incompleteIndex
            default: nil
            }
        }.limitedToMeasuredRules()
    }
}

extension InterpretationContext {
    /// Now, on the Gregorian calendar in the device's time zone and first weekday, with seasons read in the hemisphere
    /// of `locale`'s region.
    public static func current(locale: Locale = .autoupdatingCurrent) -> InterpretationContext {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        calendar.locale = locale
        calendar.firstWeekday = Calendar.autoupdatingCurrent.firstWeekday
        let southern = locale.region.map { southernRegions.contains($0.identifier) } ?? false
        return InterpretationContext(now: Date(), calendar: calendar, hemisphere: southern ? .southern : .northern)
    }

    /// Regions that lie wholly or mostly south of the equator. One that straddles it (Indonesia, Kenya, Ecuador)
    /// reads northern; a host that knows better passes its own context.
    static let southernRegions: Set<String> = [
        "AO", "AR", "AS", "AU", "BI", "BO", "BR", "BW", "CK", "CL", "FJ", "FK", "GS", "IO", "KM", "LS", "MG", "MU", "MW", "MZ", "NA", "NC", "NF", "NU",
        "NZ", "PE", "PF", "PG", "PN", "PY", "RE", "RW", "SB", "SC", "SH", "SZ", "TF", "TK", "TL", "TO", "TV", "TZ", "UY", "VU", "WF", "WS", "YT", "ZA",
        "ZM", "ZW",
    ]
}

@_spi(PoolCLI) extension QueryVocabulary {
    /// The names an index can be searched by: every name a place with photos goes by, and the auto albums with photos.
    /// A name several places share stays one name, which filters by all of them; it is shown as the name, region or
    /// country it is when all of them spell it alike, and else folded as typed. A host that searches by person adds its people.
    public init(_ names: QueryNames) {
        var byKey = [String: [QueryNames.Place]]()
        for place in names.places {
            // One or two Latin letters are a country code or an initial, which read as words ("photos of us"); 東京 is a name.
            for key in place.keys where !(key.count <= 2 && key.allSatisfy { $0.isASCII && $0.isLetter }) { byKey[key, default: []].append(place) }
        }
        var byShown = [String: (keys: Set<String>, places: [QueryNames.Place])]()
        for (key, places) in byKey {
            let parts: [(QueryNames.Place) -> String?] = [{ $0.name }, { $0.region }, { $0.country }]
            let shown = parts.lazy.compactMap { part -> String? in
                guard let first = part(places[0]), Places.key(first) == key, places.allSatisfy({ part($0) == first }) else { return nil }
                return first
            }.first ?? key
            byShown[shown, default: ([], [])].keys.insert(key)
            byShown[shown, default: ([], [])].places += places
        }
        let places = byShown.sorted { $0.key < $1.key }.map { shown, entry in
            let hemisphere: Hemisphere? = entry.places.allSatisfy { $0.coordinate.latitude < 0 } ? .southern
                : entry.places.allSatisfy { $0.coordinate.latitude > 0 } ? .northern : nil
            return QueryVocabulary.Place(name: shown, aliases: entry.keys.sorted(), hemisphere: hemisphere)
        }
        self = QueryVocabulary(places: places, categories: names.categories).withoutSearchWords()
    }
}
