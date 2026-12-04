@_spi(PoolCLI) public import PoolSearch

extension Interpretation {
    /// The reading with only what was measured to read safely offered as already chosen: dates, places and media kinds,
    /// in English. Every other certain candidate (people, text in the photo, exclusions, favourites, capture styles,
    /// sort, no screenshots, unsupported clauses, and anything in a text that does not read as English) becomes a suggestion.
    public func limitedToMeasuredRules() -> Interpretation {
        let english = isEnglish(text)
        return suggesting { c in
            guard english else { return .notMeasured }
            switch c.payload {
            case .dates, .place, .kind: return nil
            case .person, .trait, .textInPhoto, .favorites, .excludeScreenshots, .excludedText, .sort, .category, .unsupported: return .notMeasured
            }
        }
    }
}

/// Whether a text reads as English to the rules: no letter outside ASCII, none of the German words they know and no
/// date written day.month.year. German and Russian were measured on 120 searches each, too few to offer anything as chosen.
func isEnglish(_ text: String) -> Bool {
    guard !text.contains(where: { $0.isLetter && !$0.isASCII }) else { return false }
    return !tokenize(text).contains { $0.isWord && (Lexicon.germanWords.contains($0.key) || $0.key.wholeMatch(of: /\d{1,2}\.\d{1,2}\.\d{2,4}/) != nil) }
}

extension Lexicon {
    /// Words of the German lexicons that English searches do not use.
    static let germanWords: Set<String> = [
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "im", "am", "vom", "von", "aus", "mit", "und", "oder", "bei",
        "nach", "zum", "zur", "auf", "meine", "meinem", "meinen", "mein", "mir", "mich", "alle", "zeig", "zeige", "such", "suche", "finde", "gib", "schick",
        "fotos", "bilder", "bild", "aufnahmen", "letzte", "letzten", "letztes", "letzter", "letztem", "vergangene", "vergangenen", "vergangenes", "vorige",
        "vorigen", "voriges", "diese", "diesen", "dieses", "diesem", "dieser", "jahr", "jahre", "jahren", "jahres", "woche", "wochen", "monat", "monate",
        "monaten", "monats", "tag", "tage", "tagen", "tages", "sommer", "herbst", "fruhling", "fruhjahr", "januar", "februar", "marz", "mai", "juni", "juli",
        "oktober", "dezember", "janner", "marzen", "wochenende", "sonntag", "montag", "dienstag", "mittwoch", "donnerstag", "freitag", "samstag",
        "sonnabend", "seit", "ohne", "nicht", "kein", "keine", "keinen", "keiner", "keinem", "ausser", "aber", "favoriten", "lieblingsfotos",
        "lieblingsbilder", "lieblingsvideos", "videoclips", "bildschirmfotos", "bildschirmfoto", "zeitlupe", "zeitraffer", "panoramen", "aufschrift",
        "steht", "wo", "zwei", "drei", "vier", "funf", "sechs", "zehn", "gestern", "heute", "vorgestern", "weihnachten", "ostern", "silvester", "ich",
    ]
}

@_spi(PoolCLI) extension QueryVocabulary {
    /// The vocabulary without names that are the small words searches are made of ("a", "on", "photos", "me"): an index's
    /// alternate names hold some, and none may become a place or a person.
    public func withoutSearchWords() -> QueryVocabulary {
        let words = Lexicon.stop.union(Lexicon.articles).union(Lexicon.commandFillers).union(Lexicon.mediaNouns).union(Lexicon.locativeCues)
            .union(Lexicon.originCues).union(Lexicon.directionCues).union(Lexicon.personCues).union(Lexicon.meWords)
        func kept(_ name: String) -> Bool { !words.contains(tokenize(name).map(\.key).joined(separator: " ")) }
        var copy = self
        copy.places = places.compactMap { place in
            var place = place
            place.aliases = place.aliases.filter(kept)
            return kept(place.name) || !place.aliases.isEmpty ? place : nil
        }
        // A person is matched by its id too, so an id that is a search word goes with it.
        copy.people = people.compactMap { person in
            var person = person
            person.aliases = person.aliases.filter(kept)
            return kept(person.id) ? person : nil
        }
        return copy
    }
}
