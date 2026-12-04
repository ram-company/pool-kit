import Foundation
import PoolSearch
@_spi(PoolCLI) import PoolSearchGrammar
import PoolSources

/// Runs the rules on a case and reads what they applied, with every certain candidate accepted, as the scorer's prediction.
struct GrammarRunner {
    let shared = QueryInterpreter(vocabulary: DefaultVocabulary.value)

    func interpreter(for f: Fixture) -> QueryInterpreter {
        f.vocabulary.map { QueryInterpreter(vocabulary: $0.vocabulary) } ?? shared
    }

    func predict(_ f: Fixture) -> (Prediction, String) {
        let ctx = (f.context ?? .fixtures).context
        let interp = interpreter(for: f).interpret(f.text, in: ctx)
        let p = prediction(interp, accepting: interp.certain)
        return (p, describe(interp, p))
    }

    func prediction(_ interp: Interpretation, accepting ids: Set<Candidate.ID>) -> Prediction {
        let projection = interp.projection(accepting: ids)
        let q = projection.query
        let a = Set(projection.accepted)
        var p = Prediction()
        p.applied.hasDate = q.from != nil || q.to != nil
        p.applied.from = q.from
        p.applied.to = q.to
        p.applied.places = q.places
        p.applied.people = q.people
        p.applied.kinds = Set(q.kinds.map(Self.kindName))
        p.applied.traits = Set(Self.traitNames.filter { q.traits.contains($0.1) }.map(\.0))
        p.applied.words = Set(q.words.flatMap(normWords))
        p.applied.favorites = q.favoritesOnly
        p.applied.excludeScreenshots = q.excludeScreenshots
        p.applied.exclude = q.excludedTexts
        p.applied.sort = q.sort == .relevance ? nil : q.sort.rawValue
        p.applied.categories = q.categories
        p.visualText = projection.visualText
        for c in interp.candidates {
            let accepted = a.contains(c.id)
            let slot: String
            var item: Item?
            switch c.payload {
            case .dates(let f, let t): slot = "date"; item = .date(f, t)
            case .place(let s): slot = "places"; item = .place(s)
            case .person(let s): slot = "people"; item = .person(s)
            case .kind(let k): slot = "kinds"; item = .kind(Self.kindName(k))
            case .trait(let t): slot = "traits"; item = Self.traitNames.first { $0.1 == t }.map { .trait($0.0) }
            case .textInPhoto(let w): slot = "textInPhoto"; item = .word(w.joined(separator: " "))
            case .favorites: slot = "favorites"; item = .favorites
            case .excludeScreenshots: slot = "excludeScreenshots"; item = .excludeScreenshots
            case .excludedText(let s): slot = "exclude"; item = .exclude(s)
            case .sort(let s): slot = "sort"; item = .sort(s.rawValue)
            case .category(let s): slot = "categories"; item = .category(s)
            case .unsupported(let s): slot = "unsupported"; p.unsupported.append(s)
            }
            if accepted {
                p.appliedSpans.append((slot, String(interp.text[c.range])))
            } else if case .textInPhoto(let w) = c.payload {
                p.suggestions += w.map(Item.word)
            } else if let item {
                p.suggestions.append(item)
            }
        }
        return p
    }

    func describe(_ interp: Interpretation, _ p: Prediction) -> String {
        let parts = interp.candidates.map { c in "\(c.confidence == .certain ? "" : "?")\(c.payload)[\(interp.text[c.range])](\(c.reason.rawValue))" }
        return (parts + ["r=\"\(p.visualText)\""]).joined(separator: " · ")
    }

    /// The fixtures' names for kinds and capture styles.
    static func kindName(_ k: PhotoKind) -> String { k == .screenRecording ? "screenRecording" : k.rawValue }
    static let traitNames: [(String, PhotoTraits)] = [("portrait", .portrait), ("panorama", .panorama), ("sloMo", .sloMo), ("timelapse", .timelapse), ("burst", .burst)]
}
