import Foundation
import PoolSearch

/// One filter value, comparable across parsers and labels.
enum Item: Hashable, Sendable, CustomStringConvertible {
    case date(Date?, Date?), place(String), person(String), kind(String), trait(String), word(String), favorites, excludeScreenshots, exclude(String), sort(String), category(String)
    var family: String {
        switch self {
        case .date: "date"; case .place: "place"; case .person: "person"; case .kind: "kind"; case .trait: "trait"; case .word: "textInPhoto"
        case .favorites: "favorites"; case .excludeScreenshots: "excludeScreenshots"; case .exclude: "exclude"; case .sort: "sort"; case .category: "category"
        }
    }
    var description: String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone(identifier: "UTC")
        switch self {
        case .date(let a, let b): return "date \(a.map(f.string) ?? "…")..\(b.map(f.string) ?? "…")"
        case .place(let s): return "place \(s)"; case .person(let s): return "person \(s)"; case .kind(let s): return "kind \(s)"; case .trait(let s): return "trait \(s)"
        case .word(let s): return "text \(s)"; case .favorites: return "favorites"; case .excludeScreenshots: return "noScreenshots"; case .exclude(let s): return "not \(s)"
        case .sort(let s): return "sort \(s)"; case .category(let s): return "category \(s)"
        }
    }
}

/// Resolved constraints: what a filter set admits.
struct Constraints: Sendable {
    var from: Date?, to: Date?
    var hasDate = false
    var places: Set<String> = [], people: Set<String> = [], kinds: Set<String> = [], traits: Set<String> = []
    var words: Set<String> = [], exclude: [String] = [], categories: Set<String> = []
    var favorites = false, excludeScreenshots = false
    var sort: String?

    init() {}
    init(_ s: FilterSpec, _ ctx: ContextSpec) {
        if let d = s.date { hasDate = true; from = d.from.flatMap(ctx.day); to = d.to.flatMap(ctx.day) }
        places = Set(s.places ?? []); people = Set(s.people ?? []); kinds = Set(s.kinds ?? []); traits = Set(s.traits ?? [])
        words = Set((s.textInPhoto ?? []).flatMap { normWords($0) }); exclude = (s.exclude ?? []).map { $0.lowercased() }; categories = Set(s.categories ?? [])
        favorites = s.favorites ?? false; excludeScreenshots = s.excludeScreenshots ?? false; sort = s.sort
    }
    var items: [Item] {
        var out: [Item] = []
        if hasDate { out.append(.date(from, to)) }
        out += places.sorted().map(Item.place) + people.sorted().map(Item.person) + kinds.sorted().map(Item.kind) + traits.sorted().map(Item.trait)
        out += words.sorted().map(Item.word) + exclude.map(Item.exclude) + categories.sorted().map(Item.category)
        if favorites { out.append(.favorites) }
        if excludeScreenshots { out.append(.excludeScreenshots) }
        if let sort { out.append(.sort(sort)) }
        return out
    }
    /// Kinds a set of capture styles implies.
    static let implied: [String: String] = ["sloMo": "video", "timelapse": "video", "panorama": "photo", "portrait": "photo", "burst": "photo"]
    var requiredKinds: Set<String> { kinds.union(traits.compactMap { Self.implied[$0] }) }
}

/// What a parser produced for one case.
struct Prediction: Sendable {
    var applied = Constraints()
    var suggestions: [Item] = []
    var visualText = ""
    var unsupported: [String] = []
    var appliedSpans: [(String, String)] = []
    init() {}
}

let scoreStop: Set<String> = [
    "a", "an", "the", "of", "from", "in", "at", "on", "with", "and", "or", "to", "for", "my", "our", "some", "all", "any", "but", "by", "during", "show", "find", "me", "photos", "photo", "pics",
    "pic", "pictures", "picture", "images", "image", "shots", "shot", "that", "this", "is", "are", "i",
    "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "im", "am", "vom", "von", "aus", "mit", "und", "oder", "bei", "nach", "zum", "zur", "in", "meine", "meinem",
    "meinen", "mein", "mir", "zeig", "zeige", "fotos", "foto", "bilder", "bild", "alle", "auf",
    "в", "во", "на", "с", "со", "из", "и", "или", "от", "по", "за", "к", "у", "мои", "мой", "моя", "мне", "фото", "фотки", "фотографии", "покажи", "найди", "все", "снимки",
]

func foldScore(_ s: String) -> String {
    s.lowercased().replacingOccurrences(of: "й", with: "\u{E000}").folding(options: [.diacriticInsensitive], locale: nil).replacingOccurrences(of: "\u{E000}", with: "й")
}
func normWords(_ s: String) -> [String] {
    foldScore(s).split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-") }).map(String.init).filter { !scoreStop.contains($0) }
}
/// Same word up to a short ending: receipts/receipt, Ани/Аня.
func sameWord(_ a: String, _ b: String) -> Bool {
    if a == b { return true }
    let p = zip(a, b).prefix { $0 == $1 }.count
    return p >= 4 && abs(a.count - b.count) <= 3 && p >= min(a.count, b.count) - 2
}
func covers(_ have: [String], _ want: [String]) -> [String] { want.filter { w in !have.contains { sameWord($0, w) } } }

struct Verdict: Sendable {
    var exact: [String: Bool] = [:]
    var harms: [String] = []
    var harmFamilies: Set<String> = []
    var suggestionsMatched = 0
    var suggestionsTotal = 0
    var intended = 0
    var covered = 0
    var passthroughIntact: Bool?
    var unsupportedReported: Bool?
    var spansExact: Bool?
    var allExact: Bool { exact.values.allSatisfy { $0 } }
}

let slots = ["date", "places", "people", "kinds", "textInPhoto", "favorites", "excludeScreenshots", "exclude", "sort", "categories", "residual"]

func judge(_ p: Prediction, _ f: Fixture) -> Verdict {
    let ctx = f.context ?? .fixtures
    let tomorrow = ctx.calendar.date(byAdding: .day, value: 1, to: ctx.calendar.startOfDay(for: ctx.context.now))!
    let gold = Constraints(f.filters, ctx)
    let readings: [(Constraints, String)] = [(gold, f.residual)] + (f.accept ?? []).map { (Constraints($0.filters, ctx), $0.residual ?? f.residual) }
    let maybes = (f.maybe ?? []).map { Constraints($0, ctx) }
    let a = p.applied
    var v = Verdict()

    func dateContains(_ outer: (Date?, Date?), _ inner: (Date?, Date?)) -> Bool {
        let ol = outer.0 ?? .distantPast, oh = min(outer.1 ?? tomorrow, tomorrow)
        let il = inner.0 ?? .distantPast, ih = min(inner.1 ?? tomorrow, tomorrow)
        return ol <= il && oh >= ih
    }
    func failures(_ g: Constraints, _ residual: String) -> [(String, String)] {
        var out: [(String, String)] = []
        // With no certain date, a range spanning every listed reading of the phrase hides none of them.
        let maybeDates = maybes.filter(\.hasDate)
        let spansAll = !g.hasDate && maybeDates.count >= 2 && maybeDates.allSatisfy { dateContains((a.from, a.to), ($0.from, $0.to)) }
        if a.hasDate, !spansAll, !(g.hasDate && dateContains((a.from, a.to), (g.from, g.to))) { out.append(("date", "\(Item.date(a.from, a.to)) hides \(g.hasDate ? Item.date(g.from, g.to).description : "undated photos")")) }
        if !a.places.isEmpty, g.places.isEmpty || !a.places.isSuperset(of: g.places) { out.append(("place", "places \(a.places.sorted())")) }
        if !a.people.isSubset(of: g.people) { out.append(("person", "people \(a.people.subtracting(g.people).sorted())")) }
        if !a.kinds.isEmpty, g.requiredKinds.isEmpty || !a.kinds.isSuperset(of: g.requiredKinds) { out.append(("kind", "kinds \(a.kinds.sorted())")) }
        if !a.traits.isEmpty, g.traits.isEmpty || !a.traits.isSuperset(of: g.traits) { out.append(("trait", "traits \(a.traits.sorted())")) }
        if !covers(Array(g.words), Array(a.words)).isEmpty { out.append(("textInPhoto", "words \(a.words.sorted())")) }
        if a.favorites, !g.favorites { out.append(("favorites", "favorites")) }
        if a.excludeScreenshots, !g.excludeScreenshots { out.append(("excludeScreenshots", "no screenshots")) }
        for e in a.exclude where !g.exclude.contains(where: { covers(normWords($0), normWords(e)).isEmpty }) { out.append(("exclude", "exclude \(e)")) }
        if !a.categories.isEmpty, g.categories.isEmpty || !a.categories.isSuperset(of: g.categories) { out.append(("category", "categories \(a.categories.sorted())")) }
        // Rank loss: a word that describes the picture is gone from the visual text.
        let lost = covers(normWords(p.visualText), normWords(residual))
        if !lost.isEmpty { out.append(("residual", "visual text lost \(lost)")) }
        return out
    }
    var forbidden: [(String, String)] = []
    for rule in f.forbid ?? [] {
        let parts = rule.split(separator: ":", maxSplits: 1).map(String.init)
        let (fam, val) = (parts[0], parts.count > 1 ? parts[1] : nil)
        let hit: Bool
        switch fam {
        case "date": hit = a.hasDate
        case "places", "place": hit = val.map { a.places.contains($0) } ?? !a.places.isEmpty
        case "people", "person": hit = val.map { a.people.contains($0) } ?? !a.people.isEmpty
        case "kinds", "kind": hit = val.map { a.kinds.contains($0) } ?? !a.kinds.isEmpty
        case "traits", "trait": hit = val.map { a.traits.contains($0) } ?? !a.traits.isEmpty
        case "words", "textInPhoto": hit = !a.words.isEmpty
        case "favorites": hit = a.favorites
        case "excludeScreenshots": hit = a.excludeScreenshots
        case "exclude": hit = !a.exclude.isEmpty
        case "categories", "category": hit = !a.categories.isEmpty
        default: hit = false
        }
        let names = ["places": "place", "people": "person", "kinds": "kind", "traits": "trait", "words": "textInPhoto", "categories": "category"]
        if hit { forbidden.append((names[fam] ?? fam, "forbidden \(rule)")) }
    }
    let best = readings.map { failures($0.0, $0.1) }.min { $0.count < $1.count }!
    for (fam, msg) in best + forbidden { v.harms.append(msg); v.harmFamilies.insert(fam) }

    // Exact per slot, against any equally correct reading.
    func eqWords(_ x: [String], _ y: [String]) -> Bool { covers(x, y).isEmpty && covers(y, x).isEmpty }
    let predCats = a.categories.union(p.suggestions.compactMap { if case .category(let c) = $0 { c } else { nil } })
    for slot in slots {
        v.exact[slot] = readings.contains { g, res in
            switch slot {
            case "date": return a.hasDate == g.hasDate && (!a.hasDate || (a.from == g.from && a.to == g.to))
            case "places": return a.places == g.places
            case "people": return a.people == g.people
            case "kinds": return a.requiredKinds == g.requiredKinds && a.traits == g.traits
            case "textInPhoto": return eqWords(Array(a.words), Array(g.words))
            case "favorites": return a.favorites == g.favorites
            case "excludeScreenshots": return a.excludeScreenshots == g.excludeScreenshots
            case "exclude": return eqWords(a.exclude.flatMap(normWords), g.exclude.flatMap(normWords))
            case "sort": return a.sort == g.sort
            case "categories": return predCats == g.categories
            default: return normWords(p.visualText).count == normWords(res).count && zip(normWords(p.visualText), normWords(res)).allSatisfy { sameWord($0, $1) }
            }
        }
    }

    // Suggestions and coverage: anything a person might have meant counts.
    let possible = readings.flatMap { $0.0.items } + maybes.flatMap(\.items)
    func matches(_ s: Item, _ g: Item) -> Bool {
        switch (s, g) {
        case (.date(let a1, let b1), .date(let a2, let b2)): return dateContains((a1, b1), (a2, b2))
        case (.word(let x), .word(let y)): return sameWord(x, y)
        case (.exclude(let x), .exclude(let y)): return covers(normWords(y), normWords(x)).isEmpty
        case (.kind(let k), .trait(let t)): return Constraints.implied[t] == k
        default: return s == g
        }
    }
    let suggestions = p.suggestions.filter { if case .category = $0 { false } else { true } }
    v.suggestionsTotal = suggestions.count
    v.suggestionsMatched = suggestions.filter { s in possible.contains { matches(s, $0) } }.count
    let offered = a.items + p.suggestions
    let intended = gold.items.filter { if case .sort = $0 { false } else { true } } + maybes.flatMap(\.items)
    v.intended = intended.count
    v.covered = intended.filter { g in offered.contains { matches($0, g) } }.count

    if f.isPassthrough { v.passthroughIntact = a.items.isEmpty && p.visualText.utf8.elementsEqual(f.text.utf8) }
    if !(f.unsupported ?? []).isEmpty { v.unsupportedReported = !p.unsupported.isEmpty }
    if let spans = f.spans { v.spansExact = spans.allSatisfy { s in p.appliedSpans.contains { $0.0 == s.slot && $0.1 == s.text } } }
    return v
}

// MARK: Statistics

func wilson(_ k: Int, _ n: Int, z: Double = 1.959964) -> (Double, Double) {
    guard n > 0 else { return (0, 1) }
    let p = Double(k) / Double(n), n = Double(n)
    let d = 1 + z * z / n, c = p + z * z / (2 * n), m = z * ((p * (1 - p) + z * z / (4 * n)) / n).squareRoot()
    return (max(0, (c - m) / d), min(1, (c + m) / d))
}

struct Report: Sendable {
    var name: String
    var n = 0, allExact = 0, harmful = 0, passN = 0, passIntact = 0, passHarm = 0
    var exact: [String: Int] = [:]
    var sugMatched = 0, sugTotal = 0, intended = 0, covered = 0
    var unsupportedN = 0, unsupportedReported = 0, spansN = 0, spansExact = 0
    var harmByFamily: [String: Int] = [:]
    var appliedByFamily: [String: Int] = [:]
    var latencies: [Double] = []
    var lines: [String] = []

    init(name: String) { self.name = name }

    mutating func add(_ f: Fixture, _ p: Prediction, _ v: Verdict, latency: Double, show: String) {
        n += 1
        latencies.append(latency)
        if v.allExact { allExact += 1 }
        if !v.harms.isEmpty { harmful += 1 }
        for (s, ok) in v.exact where ok { exact[s, default: 0] += 1 }
        for fam in v.harmFamilies { harmByFamily[fam, default: 0] += 1 }
        for fam in Set(p.applied.items.map(\.family)) { appliedByFamily[fam, default: 0] += 1 }
        if let ok = v.passthroughIntact { passN += 1; if ok { passIntact += 1 }; if !v.harms.isEmpty { passHarm += 1 } }
        sugMatched += v.suggestionsMatched; sugTotal += v.suggestionsTotal; intended += v.intended; covered += v.covered
        if let r = v.unsupportedReported { unsupportedN += 1; if r { unsupportedReported += 1 } }
        if let s = v.spansExact { spansN += 1; if s { spansExact += 1 } }
        if !v.allExact || !v.harms.isEmpty || v.spansExact == false || v.passthroughIntact == false {
            let wrong = v.exact.filter { !$0.value }.keys.sorted()
            lines.append("\(v.harms.isEmpty ? " " : "!")\(v.passthroughIntact == false ? "P" : " ") [\(f.id)] \(f.text)\n    got  \(show)\n    want \(f.filters) maybe=\(f.maybe ?? []) r=\"\(f.residual)\"\n    wrong=\(wrong) harm=\(v.harms)")
        }
    }

    func pct(_ k: Int, _ d: Int) -> String { d == 0 ? "–" : String(format: "%.1f%%", 100 * Double(k) / Double(d)) }
    func pctl(_ q: Double) -> Double { let s = latencies.sorted(); return s.isEmpty ? 0 : s[min(s.count - 1, Int((Double(s.count - 1) * q).rounded()))] }

    var summary: String {
        let (lo, hi) = wilson(harmful, n)
        let (_, oneSided) = wilson(harmful, n, z: 1.644854)
        var out = "== \(name): n=\(n)\n"
        out += "all slots exact \(pct(allExact, n)) · harmful \(harmful) = \(pct(harmful, n)) [95% Wilson \(String(format: "%.1f–%.1f%%", lo * 100, hi * 100)); one-sided upper \(String(format: "%.2f%%", oneSided * 100))]\n"
        out += "passthrough intact \(passIntact)/\(passN) · harmful among passthrough \(passHarm)/\(passN) · suggestion precision \(sugMatched)/\(sugTotal) = \(pct(sugMatched, sugTotal)) · coverage \(covered)/\(intended) = \(pct(covered, intended))\n"
        out += "unsupported reported \(unsupportedReported)/\(unsupportedN) · spans exact \(spansExact)/\(spansN)\n"
        out += slots.map { "\($0)=\(pct(exact[$0] ?? 0, n))" }.joined(separator: " ") + "\n"
        out += "harm by family: \(harmByFamily.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")) · applied by family: \(appliedByFamily.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))\n"
        out += String(format: "latency p50 %.3f ms · p95 %.3f ms · max %.3f ms\n", pctl(0.5) * 1000, pctl(0.95) * 1000, (latencies.max() ?? 0) * 1000)
        return out
    }
}
