import Foundation
@_spi(PoolCLI) import PoolSearch

/// One slot set as labelled: dates are local days "YYYY-MM-DD" in the case's time zone, half-open.
struct FilterSpec: Codable, Hashable, Sendable {
    struct DateSpec: Codable, Hashable, Sendable { var from: String?; var to: String? }
    var date: DateSpec?
    var places: [String]?
    var people: [String]?
    var kinds: [String]?
    var traits: [String]?
    var textInPhoto: [String]?
    var favorites: Bool?
    var excludeScreenshots: Bool?
    var exclude: [String]?
    var sort: String?
    var categories: [String]?
    var isEmpty: Bool { self == FilterSpec() }
}

struct ContextSpec: Codable, Hashable, Sendable {
    var now: String
    var zone: String
    var locale: String
    var weekStart: Int
    var hemisphere: String

    static let fixtures = ContextSpec(now: "2026-11-30T12:00:00", zone: "UTC", locale: "en_US", weekStart: 2, hemisphere: "northern")
    static let english = ContextSpec(now: "2026-11-30T12:00:00", zone: "America/New_York", locale: "en_US", weekStart: 1, hemisphere: "northern")
    static let german = ContextSpec(now: "2026-11-30T12:00:00", zone: "Europe/Berlin", locale: "de_DE", weekStart: 2, hemisphere: "northern")
    static let russian = ContextSpec(now: "2026-11-30T12:00:00", zone: "Europe/Moscow", locale: "ru_RU", weekStart: 2, hemisphere: "northern")

    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone)!
        c.locale = Locale(identifier: locale)
        c.firstWeekday = weekStart
        return c
    }
    var context: InterpretationContext {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return InterpretationContext(now: f.date(from: now)!, calendar: calendar, hemisphere: hemisphere == "southern" ? .southern : .northern)
    }
    func day(_ s: String) -> Date? {
        let p = s.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }
}

struct VocabularySpec: Codable, Hashable, Sendable {
    struct Place: Codable, Hashable, Sendable { var name: String; var aliases: [String]?; var hemisphere: String? }
    struct Person: Codable, Hashable, Sendable { var id: String; var aliases: [String]? }
    var places: [Place]?
    var people: [Person]?
    var me: Bool?

    var vocabulary: QueryVocabulary {
        var v = DefaultVocabulary.value
        if let places { v.places = places.map { .init(name: $0.name, aliases: $0.aliases ?? [], hemisphere: $0.hemisphere == "southern" ? .southern : ($0.hemisphere == "northern" ? .northern : nil)) } }
        if let people { v.people = people.map { .init(id: $0.id, aliases: $0.aliases ?? []) } }
        if let me { v.supportsMe = me }
        return v
    }
}

/// An executable case: text, context, vocabulary, the certain filters, readings that are only possible,
/// equally correct alternatives, the visual text, unsupported clauses and filters that must never apply.
struct Fixture: Codable, Sendable {
    struct Accept: Codable, Sendable { var filters: FilterSpec; var residual: String? }
    struct SpanSpec: Codable, Sendable { var slot: String; var text: String }
    var id: String
    var text: String
    var tags: [String]?
    var context: ContextSpec?
    var vocabulary: VocabularySpec?
    var filters: FilterSpec
    var maybe: [FilterSpec]?
    var accept: [Accept]?
    var residual: String
    var unsupported: [String]?
    /// "date", "places", "place:Turkey", "people", "person:Anna", "kinds", "kind:video", "traits", "words", "favorites", "excludeScreenshots", "exclude", "categories".
    var forbid: [String]?
    var spans: [SpanSpec]?
    var notes: String?

    var isPassthrough: Bool { filters.isEmpty && (maybe ?? []).allSatisfy(\.isEmpty) && (unsupported ?? []).isEmpty }
}

func loadFixtures(_ url: URL, defaultContext: ContextSpec = .fixtures) throws -> [Fixture] {
    try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map {
        var f = try JSONDecoder().decode(Fixture.self, from: Data($0.utf8))
        if f.context == nil { f.context = defaultContext }
        return f
    }
}

/// The vocabulary the fixtures were labelled against.
enum DefaultVocabulary {
    static let value: QueryVocabulary = {
        let s: Hemisphere = .southern
        let places: [(String, [String], Hemisphere?)] = [
            ("Tokyo", ["Токио", "Tokio", "東京"], nil), ("Kyoto", ["Киото"], nil), ("Osaka", ["Осака"], nil), ("Paris", ["Париж"], nil), ("Nice", ["Ницца", "Nizza"], nil),
            ("Berlin", ["Берлин"], nil), ("Munich", ["München", "Мюнхен"], nil), ("Hamburg", ["Гамбург"], nil), ("Essen", ["Эссен"], nil), ("Vienna", ["Wien", "Вена"], nil),
            ("Prague", ["Prag", "Прага"], nil), ("Lisbon", ["Lissabon", "Лиссабон", "Lisboa"], nil), ("Barcelona", ["Барселона"], nil), ("Rome", ["Rom", "Рим", "Roma"], nil),
            ("Florence", ["Florenz", "Флоренция", "Firenze"], nil), ("London", ["Лондон"], nil), ("Reading", [], nil), ("Bath", [], nil), ("Split", ["Сплит"], nil),
            ("New York", ["NYC", "Нью-Йорк"], nil), ("San Francisco", ["SF"], nil), ("Bangkok", ["Бангкок"], nil), ("Chiang Mai", ["Чиангмай"], nil), ("Phuket", ["Пхукет"], nil),
            ("Bali", ["Бали"], s), ("Tbilisi", ["Тбилиси", "Tiflis"], nil), ("Georgia", ["Georgien", "Грузия"], nil), ("Jordan", ["Jordanien", "Иордания"], nil),
            ("Turkey", ["Türkei", "Türkiye", "Турция"], nil), ("Istanbul", ["Стамбул"], nil), ("Moscow", ["Moskau", "Москва"], nil),
            ("Saint Petersburg", ["St. Petersburg", "St Petersburg", "Санкт-Петербург", "Петербург", "Питер"], nil), ("Sochi", ["Сочи"], nil), ("Kazan", ["Казань"], nil),
            ("Dubai", ["Дубай"], nil), ("Seoul", ["Сеул"], nil), ("Amsterdam", ["Амстердам"], nil), ("Japan", ["Япония"], nil), ("Germany", ["Deutschland", "Германия"], nil),
            ("Thailand", ["Таиланд"], nil), ("France", ["Frankreich", "Франция"], nil), ("Italy", ["Italien", "Италия"], nil), ("Sydney", ["Сидней"], s), ("Melbourne", ["Мельбурн"], s),
            ("Cape Town", ["Kapstadt", "Кейптаун"], s), ("Buenos Aires", ["Буэнос-Айрес"], s), ("Victoria", [], nil), ("Mobile", [], nil),
        ]
        let people: [(String, [String])] = [
            ("Anna", ["Аня", "Анна"]), ("Max", ["Макс"]), ("Mom", ["Mum", "Mama", "Mutti", "мама"]), ("Dad", ["Papa", "Vati", "папа"]), ("Lena", ["Лена"]), ("Oleg", ["Олег"]),
            ("Jordan", []), ("Sydney", []), ("Grace", []), ("June", []), ("Sasha", ["Саша"]),
        ]
        return QueryVocabulary(places: places.map { .init(name: $0.0, aliases: $0.1, hemisphere: $0.2) }, people: people.map { .init(id: $0.0, aliases: $0.1) }, supportsMe: true,
                               categories: ["receipt", "document", "food", "pet", "ticket", "menu", "whiteboard", "meme", "qr_code", "handwriting"])
    }()
}
