import Foundation
import PoolSearch

/// A vocabulary name as token keys, with the inflected forms its last word may take.
struct NameEntry: Sendable {
    let canonical: String
    let keys: [String]
    let lastForms: Set<String>
    let cyrillic: Bool
    /// An ordinary word too: never certain.
    let homonym: Bool
    /// Also another name: certain only capitalised after a strong cue.
    let nameHomonym: Bool
    let hemisphere: Hemisphere?
}

enum NameMatch { case exact, inflected, fuzzy }

/// Russian case endings by the ending of the dictionary form (cities and first names).
func russianForms(_ base: String) -> Set<String> {
    var forms: Set<String> = [base]
    func swap(_ drop: Int, _ endings: [String]) {
        let stem = String(base.dropLast(drop))
        guard stem.count >= 2 else { return }
        for e in endings { forms.insert(stem + e) }
    }
    if base.hasSuffix("ия") { swap(2, ["ии", "ию", "ией"]) }
    else if base.hasSuffix("а") { swap(1, ["ы", "и", "е", "у", "ой", "ою", "ей"]) }
    else if base.hasSuffix("я") { swap(1, ["и", "е", "ю", "ей", "ею"]) }
    else if base.hasSuffix("й") { swap(1, ["я", "ю", "е", "ем", "и"]) }
    else if base.hasSuffix("ь") { swap(1, ["и", "ю", "я", "е", "ем", "ью"]) }
    else if let last = base.last, !"оиуеэыюё".contains(last) { swap(0, ["а", "у", "е", "ом", "ем"]) }
    return forms
}

/// Whether a Russian form after в/на means being there (prepositional) rather than going there.
func isRussianLocative(_ token: String, base: String) -> Bool {
    if token == base { return base.last.map { "оиуеэыюё".contains($0) } ?? false }
    return token.hasSuffix("е") || token.hasSuffix("и")
}

func buildEntries(_ items: [(canonical: String, aliases: [String], hemisphere: Hemisphere?)], otherNames: Set<String>) -> [NameEntry] {
    var out: [NameEntry] = []
    for item in items {
        for alias in Set([item.canonical] + item.aliases) {
            let keys = tokenize(alias).filter(\.isWord).map(\.key)
            guard let last = keys.last else { continue }
            let cyr = isCyrillic(last)
            var forms: Set<String> = cyr ? russianForms(last) : [last]
            // Hyphenated Russian names inflect the last part: "Нью-Йорке".
            if cyr, let dash = last.lastIndex(of: "-") {
                let head = String(last[...dash]), tail = String(last[last.index(after: dash)...])
                forms.formUnion(russianForms(tail).map { head + $0 })
            }
            let joined = keys.joined(separator: " ")
            // A name that is both a place and a person in this index ("Jordan", "Sydney") is never certain.
            let homonym = Lexicon.wordHomonyms.contains(joined) || otherNames.contains(joined)
            let nameHomonym = Lexicon.nameHomonyms.contains(joined)
            out.append(NameEntry(canonical: item.canonical, keys: keys, lastForms: forms, cyrillic: cyr, homonym: homonym, nameHomonym: nameHomonym, hemisphere: item.hemisphere))
        }
    }
    return out.sorted { $0.keys.count > $1.keys.count }
}

/// Optimal string alignment distance (Damerau–Levenshtein with adjacent transpositions).
func osa(_ a: String, _ b: String) -> Int {
    let a = Array(a), b = Array(b)
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in 0...a.count { d[i][0] = i }
    for j in 0...b.count { d[0][j] = j }
    for i in 1...a.count {
        for j in 1...b.count {
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1) }
        }
    }
    return d[a.count][b.count]
}

func matchName(_ entries: [NameEntry], _ tokens: [Token], _ claimed: [Bool], at i: Int) -> (NameEntry, Int, NameMatch)? {
    func free(_ k: Int) -> Bool { k < tokens.count && tokens[k].isWord && !claimed[k] }
    for e in entries {
        let n = e.keys.count
        guard i + n <= tokens.count, (i..<(i + n)).allSatisfy(free) else { continue }
        if (0..<(n - 1)).allSatisfy({ tokens[i + $0].key == e.keys[$0] }) {
            let t = tokens[i + n - 1].key
            if t == e.keys[n - 1] { return (e, n, .exact) }
            if e.lastForms.contains(t) { return (e, n, .inflected) }
        }
    }
    guard free(i) else { return nil }
    let key = tokens[i].key
    guard key.count >= 5, !isCyrillic(key), !Lexicon.stop.contains(key) else { return nil }
    for e in entries where e.keys.count == 1 && !e.cyrillic {
        let w = e.keys[0]
        if w.count >= 5, abs(w.count - key.count) <= 1, w.first == key.first, osa(key, w) == 1 { return (e, 1, .fuzzy) }
    }
    return nil
}
