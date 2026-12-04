import Foundation
@_spi(PoolCLI) public import PoolSearch
import PoolSources

/// Reads one search text into candidates by rules: deterministic, no model, no globals. English first; German and Russian too.
@_spi(PoolCLI) public struct QueryInterpreter: QueryInterpreting {
    let vocabulary: QueryVocabulary
    let places: [NameEntry]
    let people: [NameEntry]

    public init(vocabulary: QueryVocabulary) {
        self.vocabulary = vocabulary
        let placeKeys = Set(vocabulary.places.flatMap { [$0.name] + $0.aliases }.map { tokenize($0).map(\.key).joined(separator: " ") })
        let personKeys = Set(vocabulary.people.flatMap { [$0.id] + $0.aliases }.map { tokenize($0).map(\.key).joined(separator: " ") })
        places = buildEntries(vocabulary.places.map { ($0.name, $0.aliases, $0.hemisphere) }, otherNames: personKeys)
        people = buildEntries(vocabulary.people.map { ($0.id, $0.aliases, nil) }, otherNames: placeKeys)
    }

    public func interpret(_ text: String, in context: InterpretationContext) -> Interpretation {
        var context = context
        if context.calendar.identifier != .gregorian {
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = context.calendar.timeZone
            gregorian.locale = context.calendar.locale
            gregorian.firstWeekday = context.calendar.firstWeekday
            gregorian.minimumDaysInFirstWeek = context.calendar.minimumDaysInFirstWeek
            context.calendar = gregorian
        }
        var reader = Reader(text: text, tokens: tokenize(text), interpreter: self, context: context)
        reader.run()
        return reader.result()
    }
}

struct Draft {
    var span: Range<Int>
    var payloads: [Candidate.Payload]
    var reason: Candidate.Reason
    var removesText = true
    var isDate = false
    var isSort = false
    var certain: Bool { reason == .certain && payloads.count == 1 }
}

struct Reader {
    let text: String
    let tokens: [Token]
    let interpreter: QueryInterpreter
    let context: InterpretationContext
    var claimed: [Bool]
    var drafts: [Draft] = []

    init(text: String, tokens: [Token], interpreter: QueryInterpreter, context: InterpretationContext) {
        self.text = text
        self.tokens = tokens
        self.interpreter = interpreter
        self.context = context
        claimed = Array(repeating: false, count: tokens.count)
    }

    // MARK: Helpers

    func word(_ k: Int) -> String? { k >= 0 && k < tokens.count && tokens[k].isWord ? tokens[k].key : nil }
    func free(_ k: Int) -> String? { k >= 0 && k < tokens.count && tokens[k].isWord && !claimed[k] ? tokens[k].key : nil }
    func isEnd(_ k: Int) -> Bool { k >= tokens.count || !tokens[k].isWord }
    func phrase(_ p: [String], at i: Int) -> Bool {
        i + p.count <= tokens.count && (0..<p.count).allSatisfy { free(i + $0) == p[$0] }
    }
    /// Nothing but filler before `i`: "show me", "photos of", "my".
    func isStart(_ i: Int) -> Bool {
        let filler = Lexicon.commandFillers.union(Lexicon.mediaNouns).union(["me", "my", "all", "the", "some", "our", "mir", "meine", "мои", "мне", "of", "von"])
        return (0..<i).allSatisfy { !tokens[$0].isWord || filler.contains(tokens[$0].key) }
    }
    mutating func add(_ d: Draft, claim: Range<Int>? = nil) {
        for k in (claim ?? d.span) where k < claimed.count { claimed[k] = true }
        drafts.append(d)
    }
    func lowered(_ r: Range<Int>) -> String { r.filter { tokens[$0].isWord }.map { tokens[$0].text.lowercased() }.joined(separator: " ") }
    func isMedia(_ k: Int) -> Bool { word(k).map { Lexicon.mediaNouns.contains($0) || Lexicon.videoPlural.contains($0) || Lexicon.screenshotWords.contains($0) } ?? false }

    // MARK: Run

    mutating func run() {
        quotesAndTextCues()
        negations()
        dates()
        kinds()
        favorites()
        persons()
        placesPass()
        categories()
        sortWords()
        settle()
    }

    // MARK: Text in the photo

    mutating func quotesAndTextCues() {
        var i = 0
        while i < tokens.count {
            guard tokens[i].kind == .quote, let close = closingQuote(after: i) else { i += 1; continue }
            let inner = (i + 1)..<close
            let words = inner.filter { tokens[$0].isWord }.map { tokens[$0].text.lowercased() }
            guard !words.isEmpty else { i = close + 1; continue }
            var start = i
            var cue = false
            for c in Lexicon.strongTextCues + Lexicon.weakTextCues + [["text"], ["the", "word"], ["aufschrift"], ["надпись"], ["надписью"]] where c.count <= i {
                if (0..<c.count).allSatisfy({ word(i - c.count + $0) == c[$0] }) {
                    cue = true
                    // A noun cue ("надпись", "Aufschrift") is also what the picture shows: it stays visual text.
                    if !(c.count == 1 && ["text", "aufschrift", "надпись"].contains(c[0])) { start = i - c.count }
                    break
                }
            }
            var end = close + 1
            if !cue, let after = word(close + 1), ["written", "printed", "geschrieben", "написано"].contains(after) { cue = true; end = close + 2 }
            // A negated quote ("without "EXIT"") cannot be a filter.
            if let n = negatorEnding(at: start - 1) {
                add(Draft(span: n..<(close + 1), payloads: [.unsupported(text(n..<(close + 1)))], reason: .certain))
            } else {
                add(Draft(span: start..<end, payloads: [.textInPhoto(words)], reason: cue ? .certain : .quotedWithoutCue))
            }
            i = end
        }
        for cue in Lexicon.strongTextCues + Lexicon.weakTextCues.filter({ $0 != ["text"] && $0 != ["the", "word"] && $0 != ["aufschrift"] }) {
            for at in tokens.indices where phrase(cue, at: at) {
                var end = at + cue.count
                var words: [String] = []
                while let w = free(end), words.count < 4, !(words.count >= 1 && (Lexicon.locativeCues.contains(w) || Lexicon.originCues.contains(w) || Lexicon.conjunctions.contains(w))) {
                    words.append(tokens[end].text.lowercased()); end += 1
                }
                guard let firstWord = words.first, !Lexicon.stop.contains(fold(firstWord)) else { continue }
                // A date word may be the sign's own text ("CLOSED TODAY"), so the negated clause claims it too.
                if let n = negatorEnding(at: at - 1) {
                    add(Draft(span: n..<end, payloads: [.unsupported(text(n..<end))], reason: .certain))
                    continue
                }
                let strong = Lexicon.strongTextCues.contains(cue)
                add(Draft(span: at..<end, payloads: [.textInPhoto(words)], reason: strong ? .certain : .weakCue))
            }
        }
    }

    /// The quote mark that closes one opened at `i`: the next mark. Candidates and the visual text both pair marks by it.
    func closingQuote(after i: Int) -> Int? { ((i + 1)..<tokens.count).first { tokens[$0].kind == .quote } }

    func text(_ r: Range<Int>) -> String { String(text[tokens[r.lowerBound].range.lowerBound..<tokens[r.upperBound - 1].range.upperBound]) }

    /// The negator that ends right before token `end` (inclusive), if any: its first token.
    func negatorEnding(at end: Int) -> Int? {
        for n in Lexicon.strongNegators + Lexicon.containingNegators + Lexicon.weakNegators {
            let s = end - n.count + 1
            if s >= 0, (0..<n.count).allSatisfy({ word(s + $0) == n[$0] }) { return s }
        }
        return nil
    }

    // MARK: Negation, before anything positive

    mutating func negations() {
        var i = 0
        while i < tokens.count {
            guard free(i) != nil else { i += 1; continue }
            var neg: [String]?
            var strength = 0
            for (s, list) in [(2, Lexicon.strongNegators), (1, Lexicon.containingNegators), (0, Lexicon.weakNegators)] {
                if let n = list.first(where: { phrase($0, at: i) }) { neg = n; strength = s; break }
            }
            guard let n = neg else { i += 1; continue }
            let first = (0..<i).allSatisfy { !tokens[$0].isWord }
            if strength == 0, word(i - 1) == "do" || ["only", "just", "bad", "so", "too", "sure"].contains(word(i + 1) ?? "") { i += 1; continue }
            var j = i + n.count
            while let a = free(j), Lexicon.articles.contains(a) || ["any", "some"].contains(a) { j += 1 }
            guard j < tokens.count else { i += 1; continue }
            var unsupportedEnd = negatedFilterEnd(at: j)
            // "not today mug", "no parking sign": a weak negation opening the text may be the thing itself,
            // so there it only yields "no screenshots" or a suggestion, never a dropped clause.
            if strength == 0, first, let end = unsupportedEnd, !(end == j + 1 && Lexicon.screenshotWords.contains(word(j) ?? "")) {
                // Claimed with no candidate: the words stay visual text and nothing reads them as positive.
                for k in i..<end { claimed[k] = true }
                unsupportedEnd = nil; i = end; continue
            }
            if let end = unsupportedEnd {
                // "no screenshots" is the one negated kind PhotoQuery can say.
                if end == j + 1, let k = word(j), Lexicon.screenshotWords.contains(k) {
                    add(Draft(span: i..<end, payloads: [.excludeScreenshots], reason: .certain))
                } else {
                    add(Draft(span: i..<end, payloads: [.unsupported(text(i..<end))], reason: .certain))
                }
                i = end
                continue
            }
            // A visual phrase: up to three words, "X and Y" gives two.
            var parts: [Range<Int>] = []
            var k = j, partStart = j
            while k < tokens.count, let w = free(k), k - j < 6 {
                if Lexicon.conjunctions.contains(w) {
                    if k > partStart { parts.append(partStart..<k) }
                    partStart = k + 1
                } else if (Lexicon.locativeCues.contains(w) || Lexicon.originCues.contains(w) || ["but", "aber", "но"].contains(w)) && k > partStart {
                    break
                } else if k - partStart >= 3 { break }
                k += 1
            }
            if k > partStart { parts.append(partStart..<k) }
            guard let last = parts.last else { i += 1; continue }
            // "no parking sign", "no makeup selfie": the negation belongs to the thing.
            if let next = word(last.upperBound), Lexicon.signNouns.contains(next) || ["selfie", "selfies"].contains(next) { i = last.upperBound; continue }
            for (idx, p) in parts.enumerated() {
                let head = tokens[p.upperBound - 1].key
                let reason: Candidate.Reason
                switch strength {
                case 2: reason = .certain
                case 1: reason = Lexicon.removableThings.contains(head) ? .certain : .negationScope
                default: reason = .negationScope
                }
                let span = idx == 0 ? i..<p.upperBound : (p.lowerBound - 1)..<p.upperBound
                add(Draft(span: span, payloads: [.excludedText(lowered(p))], reason: reason))
            }
            i = last.upperBound
        }
    }

    /// Where a negated date, place, person or kind starting at `j` ends; nil for a visual phrase.
    func negatedFilterEnd(at j: Int) -> Int? {
        let g = DateGrammar(tokens: tokens, claimed: claimed, context: context, hemispheres: [context.hemisphere])
        if let d = g.match(at: j) { return d.claim.upperBound }
        func place(at start: Int) -> Int? {
            var k = start
            if let w = free(k), Lexicon.locativeCues.contains(w) || Lexicon.originCues.contains(w) || Lexicon.directionCues.contains(w) { k += 1 }
            guard let (_, len, m) = matchName(interpreter.places, tokens, claimed, at: k), m != .fuzzy else { return nil }
            return k + len
        }
        if var end = place(at: j) {
            while let c = free(end), Lexicon.conjunctions.contains(c), let next = place(at: end + 1) { end = next }
            return end
        }
        // People, with "and"/"or" between them: "without Max and Anna".
        var end = j, any = false
        while true {
            if let (_, len, m) = matchName(interpreter.people, tokens, claimed, at: end), m != .fuzzy { end += len; any = true }
            else if let w = free(end), Lexicon.meWords.contains(w), w != "мы" { end += 1; any = true }
            else { break }
            if let c = free(end), Lexicon.conjunctions.contains(c), free(end + 1) != nil { end += 1 } else { break }
        }
        if any { return end > j && Lexicon.conjunctions.contains(word(end - 1) ?? "") ? end - 1 : end }
        if let w = free(j), Lexicon.screenshotWords.contains(w) || Lexicon.videoPlural.contains(w) || Lexicon.videoSingular.contains(w) { return j + 1 }
        if phrase(["live", "photos"], at: j) || phrase(["screen", "recordings"], at: j) { return j + 2 }
        if let w = free(j), w.hasPrefix("panoram") || w.hasPrefix("timelaps") || w.hasPrefix("time-laps") || w.hasPrefix("slo") { return j + 1 }
        return nil
    }

    // MARK: Dates

    mutating func dates() {
        // A place in the other hemisphere makes a bare season ambiguous.
        var hemispheres = [context.hemisphere]
        for i in tokens.indices {
            if let (e, _, m) = matchName(interpreter.places, tokens, claimed, at: i), m != .fuzzy, let h = e.hemisphere, h != context.hemisphere, !hemispheres.contains(h) { hemispheres.append(h) }
        }
        var i = 0
        while i < tokens.count {
            let g = DateGrammar(tokens: tokens, claimed: claimed, context: context, hemispheres: hemispheres)
            guard free(i) != nil, var m = g.match(at: i) else { i += 1; continue }
            // "2024 or 2025": the range covering both; certain only when the years are adjacent.
            if m.readings.count == 1, let c = free(m.claim.upperBound), Lexicon.conjunctions.contains(c) || c == "-" {
                var g2 = g
                g2 = DateGrammar(tokens: tokens, claimed: claimed, context: context, hemispheres: hemispheres)
                if let b = g2.match(at: m.claim.upperBound + 1), b.readings.count == 1, let af = m.readings[0].from, let at = m.readings[0].to, let bf = b.readings[0].from, let bt = b.readings[0].to {
                    let adjacent = at == bf || bt == af
                    let both = (m.reason == .certain || m.reason == .bareNumber) && (b.reason == .certain || b.reason == .bareNumber) && (m.reason == .certain || b.reason == .certain)
                    let r: Reading = (min(af, bf), max(at, bt))
                    m = DateMatch(claim: m.claim.lowerBound..<b.claim.upperBound, span: m.span.lowerBound..<b.span.upperBound, readings: [r],
                                  reason: adjacent && both ? .certain : .coordination)
                }
            }
            let payloads = m.readings.map { Candidate.Payload.dates(from: $0.from, to: $0.to) }
            var d = Draft(span: m.span, payloads: payloads, reason: m.readings.count > 1 && m.reason == .certain ? .alternatives : m.reason, removesText: m.removesText, isDate: true)
            if !m.removesText { d.span = m.span }
            add(d, claim: m.claim)
            i = m.claim.upperBound
        }
    }

    // MARK: Kinds and capture styles

    mutating func kinds() {
        func trait(_ t: PhotoTraits, _ span: Range<Int>, certain: Bool, removes: Bool = true) -> Draft {
            Draft(span: span, payloads: [.trait(t)], reason: certain ? .certain : .subjectPhrase, removesText: removes)
        }
        var i = 0
        while i < tokens.count {
            guard let w = free(i) else { i += 1; continue }
            let next = free(i + 1)
            let subject = next.map { Lexicon.subjectFollowers.contains($0) } ?? false
            // Two-word kinds.
            if (w == "screen" && ["recording", "recordings"].contains(next ?? "")) || (w == "запись" || w == "записи") && next == "экрана" {
                add(Draft(span: i..<(i + 2), payloads: [.kind(.screenRecording)], reason: .certain)); i += 2; continue
            }
            if w.hasPrefix("bildschirmaufnahme") { add(Draft(span: i..<(i + 1), payloads: [.kind(.screenRecording)], reason: .certain)); i += 1; continue }
            if w == "screen", ["shots", "shot"].contains(next ?? "") { add(Draft(span: i..<(i + 2), payloads: [.kind(.screenshot)], reason: .certain)); i += 2; continue }
            if (w == "live" && ["photos", "photo", "pics", "pictures", "fotos"].contains(next ?? "")) || (w == "живые" && next == "фото") || w == "live-fotos" || w == "live-photos" {
                let len = w.contains("-") ? 1 : 2
                if free(i + len).map({ Lexicon.subjectFollowers.contains($0) }) ?? false { i += len; continue }
                add(Draft(span: i..<(i + len), payloads: [.kind(.live)], reason: .certain)); i += len; continue
            }
            if Lexicon.screenshotWords.contains(w) {
                if !subject { add(Draft(span: i..<(i + 1), payloads: [.kind(.screenshot)], reason: .certain)) }
                i += 1; continue
            }
            if Lexicon.videoPlural.contains(w) {
                // "screenshots of youtube videos": the videos are what the screenshot shows.
                let ofSomething = ["of", "about", "von", "über"].contains(word(i - 1) ?? "") || ["of", "about"].contains(word(i - 2) ?? "")
                if !subject && !ofSomething { add(Draft(span: i..<(i + 1), payloads: [.kind(.video)], reason: .certain)) }
                i += 1; continue
            }
            if Lexicon.videoSingular.contains(w) {
                if !subject, isEnd(i + 1) || Lexicon.afterVideoSingular.contains(next ?? "-") { add(Draft(span: i..<(i + 1), payloads: [.kind(.video)], reason: .certain)) }
                i += 1; continue
            }
            // Panorama: plural or a media noun makes it the capture style; alone it is usually the view.
            if ["panoramas", "panos", "panoramen"].contains(w) || w.hasPrefix("panoramafoto") || w.hasPrefix("panoramabild") || w.hasPrefix("panoramaaufnahme") || w == "панорамные" {
                let len = (w == "панорамные" && isMedia(i + 1)) ? 2 : 1
                add(trait(.panorama, i..<(i + len), certain: true)); i += len; continue
            }
            if ["panorama", "pano", "панорама", "панорамы", "панораму"].contains(w), !subject {
                if isMedia(i + 1) || next == "mode" { add(trait(.panorama, i..<(i + 2), certain: true)); i += 2; continue }
                add(trait(.panorama, i..<(i + 1), certain: false, removes: false)); i += 1; continue
            }
            // Portrait mode, not a portrait of someone.
            if w == "portrait", next == "mode" {
                let after = free(i + 2)
                if after.map({ Lexicon.subjectFollowers.contains($0) }) ?? false { i += 2; continue }
                let certain = isEnd(i + 2) || isMedia(i + 2) || word(i - 1) == "in" || ["of", "with"].contains(after ?? "")
                var span = i..<(i + 2)
                if word(i - 1) == "in", free(i - 1) != nil { span = (i - 1)..<(i + 2) }
                if isMedia(i + 2) { span = span.lowerBound..<(i + 3) }
                add(trait(.portrait, span, certain: certain)); i = span.upperBound; continue
            }
            if ["portratmodus", "porträtmodus"].contains(w) || (["портретный", "портретном"].contains(w) && ["режим", "режиме"].contains(next ?? "")) {
                let len = w.hasPrefix("портрет") ? 2 : 1
                add(trait(.portrait, i..<(i + len), certain: true)); i += len; continue
            }
            if ["portrait", "portraits", "portrat", "portrats", "portrats", "портрет", "портреты"].contains(w), !subject {
                add(trait(.portrait, i..<(i + 1), certain: false, removes: false)); i += 1; continue
            }
            // Slow motion and time-lapse.
            var styleLen = 0
            var style: PhotoTraits?
            if ["slo-mo", "slomo", "slow-mo", "slowmo", "zeitlupe", "слоумо", "слоу-мо"].contains(w) { style = .sloMo; styleLen = 1 }
            if w == "slow", next == "motion" { style = .sloMo; styleLen = 2 }
            if ["timelapse", "timelapses", "time-lapse", "time-lapses", "zeitraffer", "таймлапс", "таймлапсы"].contains(w) { style = .timelapse; styleLen = 1 }
            if w == "time", ["lapse", "lapses"].contains(next ?? "") { style = .timelapse; styleLen = 2 }
            if let style {
                let after = i + styleLen
                if free(after).map({ Lexicon.subjectFollowers.contains($0) }) ?? false { i = after; continue }
                var end = after
                if let v = free(after), Lexicon.videoPlural.contains(v) || Lexicon.videoSingular.contains(v) { end += 1 }
                let plural = w.hasSuffix("s") && w != "slo-mos"
                let certain = end > after || isEnd(after) || isMedia(after) || ["of", "from", "von"].contains(free(after) ?? "") || word(i - 1) == "in" || plural || w == "zeitlupe" || w == "zeitraffer"
                add(trait(style, i..<end, certain: certain)); i = end; continue
            }
            if w == "bursts" || (w == "burst" && (isMedia(i + 1) || ["mode", "shots"].contains(next ?? ""))) {
                let len = w == "bursts" ? 1 : 2
                add(trait(.burst, i..<(i + len), certain: true)); i += len; continue
            }
            i += 1
        }
    }

    // MARK: Favourites

    mutating func favorites() {
        for i in tokens.indices {
            guard let w = free(i) else { continue }
            if Lexicon.favoriteWords.contains(w) || Lexicon.favoriteCompounds.contains(w) {
                if let n = free(i + 1), Lexicon.favoriteObjects.contains(n) { continue }
                var start = i
                if ["in", "в", "aus", "из"].contains(word(i - 1) ?? ""), free(i - 1) != nil { start = i - 1 }
                add(Draft(span: start..<(i + 1), payloads: [.favorites], reason: .certain))
            } else if Lexicon.favoriteAdjectives.contains(w), isMedia(i + 1), free(i + 1) != nil {
                add(Draft(span: i..<(i + 2), payloads: [.favorites], reason: .certain))
            }
        }
    }

    // MARK: People

    func personAt(_ k: Int) -> (String, Int, NameMatch, NameEntry?)? {
        if let w = free(k), Lexicon.meWords.contains(w), interpreter.vocabulary.supportsMe { return ("me", 1, .exact, nil) }
        if let (e, len, m) = matchName(interpreter.people, tokens, claimed, at: k) { return (e.canonical, len, m, e) }
        return nil
    }

    mutating func persons() {
        var i = 0
        while i < tokens.count {
            guard free(i) != nil, let (id, len, match, entry) = personAt(i) else { i += 1; continue }
            let prev = word(i - 1), next = word(i + len)
            // "Jordan in Jordan": after "in" a name that is also a place is the place.
            if let p = prev, Lexicon.locativeCues.contains(p) || Lexicon.originCues.contains(p) || Lexicon.directionCues.contains(p), matchName(interpreter.places, tokens, claimed, at: i) != nil { i += 1; continue }
            let end = i + len
            var start = i
            if id == "me" {
                let w = tokens[i].key
                if let p = prev, Lexicon.meCommandVerbs.contains(p) { i += 1; continue }
                if w == "мы" {
                    // "мы с Аней": me and Anna.
                    guard ["с", "со"].contains(next ?? "") else { i += 1; continue }
                }
            }
            var reason: Candidate.Reason = .certain
            var strongCue = false
            let neighbourName: Bool = {
                if let p = prev, Lexicon.conjunctions.contains(p), i >= 2, drafts.contains(where: { $0.span.upperBound == i - 1 && $0.payloads.contains { if case .person = $0 { true } else { false } } }) { return true }
                if let n = next, Lexicon.conjunctions.contains(n) || n == "с" || n == "со", personAt(end + 1) != nil { return true }
                return false
            }()
            if let p = prev, Lexicon.personCues.contains(p), free(i - 1) != nil { start = i - 1; strongCue = true }
            else if prev == "of", free(i - 1) != nil { start = i - 1 }
            else if let p = prev, ["von", "vom"].contains(p) {
                if isMedia(i - 2) || isStart(i - 1) { start = i - 1 } else { reason = .direction }
            } else if let p = prev, Lexicon.mediaNouns.contains(p), isCyrillic(p) {
                // "фото Ани": a genitive after a media noun.
            } else if neighbourName {
                strongCue = true
            } else if isStart(i), isEnd(end) || next.map({ Lexicon.locativeCues.contains($0) || Lexicon.conjunctions.contains($0) || ["on", "with", "mit", "с", "at", "playing", "smiling"].contains($0) }) ?? true {
            } else {
                reason = .noCue
            }
            if tokens[end - 1].possessive { reason = .possessive }
            if match == .fuzzy { reason = .fuzzy }
            if let e = entry, e.homonym || (e.nameHomonym && !(strongCue && tokens[i].capitalized)) { reason = .homonym }
            if end < tokens.count, tokens[end].isWord, tokens[end].capitalized, !Lexicon.stop.contains(tokens[end].key), personAt(end) == nil,
               matchName(interpreter.places, tokens, claimed, at: end) == nil, DateGrammar.monthWords[tokens[end].key] == nil {
                reason = .followedByName
            }
            add(Draft(span: start..<end, payloads: [.person(id)], reason: reason))
            i = end
        }
        // "Anna or Max": people are all required, so "or" can only be a suggestion for each.
        for (n, d) in drafts.enumerated() where d.payloads.contains(where: { if case .person = $0 { true } else { false } }) {
            let before = word(d.span.lowerBound - 1), after = word(d.span.upperBound)
            if Lexicon.orWords.contains(before ?? "") || Lexicon.orWords.contains(after ?? "") { drafts[n].reason = d.reason == .certain ? .coordination : d.reason }
        }
    }

    // MARK: Places

    mutating func placesPass() {
        var i = 0
        var lastCertainEnd: Int?
        while i < tokens.count {
            guard free(i) != nil, let (e, len, match) = matchName(interpreter.places, tokens, claimed, at: i) else { i += 1; continue }
            let end = i + len
            var cueAt = i - 1
            if let a = word(cueAt), Lexicon.articles.contains(a), let c = word(cueAt - 1), Lexicon.locativeCues.contains(c) || Lexicon.originCues.contains(c) || Lexicon.directionCues.contains(c) { cueAt -= 1 }
            let cue = cueAt >= 0 && !claimed[cueAt] ? word(cueAt) : nil
            var start = i
            var reason: Candidate.Reason = .certain
            var strongCue = false
            let lastKey = tokens[end - 1].key
            if let c = cue, Lexicon.locativeCues.contains(c) {
                start = cueAt
                strongCue = true
                if e.cyrillic, ["в", "во", "на"].contains(c), !isRussianLocative(lastKey, base: e.keys.last!) { reason = .direction }
                if let m = word(cueAt - 1), Lexicon.motionNouns.contains(m) { reason = .direction }
            } else if let c = cue, Lexicon.originCues.contains(c) {
                start = cueAt
                let before = cueAt - 1
                if !(isStart(cueAt) || isMedia(before) || (before >= 0 && claimed[before])) { reason = .direction }
            } else if let c = cue, Lexicon.directionCues.contains(c) {
                start = cueAt
                reason = .direction
            } else if let c = cue, Lexicon.conjunctions.contains(c), lastCertainEnd == cueAt {
                start = cueAt
            } else if isStart(i), isEnd(end) || word(end).map({ Lexicon.locativeCues.contains($0) || DateGrammar.temporalPreps.contains($0) || ["during", "with", "mit"].contains($0) }) ?? true || (end < tokens.count && claimed[end])
                        || (Lexicon.conjunctions.contains(word(end) ?? "") && matchName(interpreter.places, tokens, claimed, at: end + 1).map { !$0.0.homonym && $0.2 != .fuzzy } == true) {
            } else {
                reason = .noCue
            }
            // "Lisbon and Porto": a filter on the known one would hide the other.
            if let c = word(end), Lexicon.conjunctions.contains(c), let n = free(end + 1), !Lexicon.stop.contains(n), matchName(interpreter.places, tokens, claimed, at: end + 1) == nil,
               DateGrammar(tokens: tokens, claimed: claimed, context: context, hemispheres: [context.hemisphere]).match(at: end + 1) == nil {
                reason = .coordination
            }
            if end < tokens.count, tokens[end].isWord, tokens[end].capitalized, free(end) != nil, !Lexicon.stop.contains(tokens[end].key),
               matchName(interpreter.places, tokens, claimed, at: end) == nil, DateGrammar.monthWords[tokens[end].key] == nil {
                reason = .followedByName
            }
            if match == .fuzzy { reason = .fuzzy }
            if e.homonym || (e.nameHomonym && !(strongCue && tokens[i].capitalized)) { reason = .homonym }
            add(Draft(span: start..<end, payloads: [.place(e.canonical)], reason: reason))
            lastCertainEnd = reason == .certain ? end : nil
            i = end
        }
    }

    // MARK: Categories: a suggestion, and the word stays visual text

    mutating func categories() {
        let allowed = interpreter.vocabulary.categories
        var seen: Set<String> = []
        for i in tokens.indices {
            guard let w = word(i), !claimed[i] else { continue }
            for (cat, words) in Lexicon.categories where allowed.contains(cat) && !seen.contains(cat) {
                var hit = words.contains(w)
                if w == "boarding", !["pass", "passes"].contains(word(i + 1) ?? "") { hit = false }
                if w == "qr", !["code", "codes", "kod", "код", "коды"].contains(word(i + 1) ?? "") { hit = false }
                guard hit else { continue }
                seen.insert(cat)
                drafts.append(Draft(span: i..<(i + 1), payloads: [.category(cat)], reason: .classifier, removesText: false))
            }
        }
    }

    // MARK: Sort

    mutating func sortWords() {
        for (phrases, order) in [(Lexicon.sortNewest, PhotoQuery.Sort.newest), (Lexicon.sortOldest, .oldest)] {
            for p in phrases {
                for at in tokens.indices where phrase(p, at: at) {
                    var d = Draft(span: at..<(at + p.count), payloads: [.sort(order)], reason: .certain)
                    d.isSort = true
                    add(d)
                }
            }
        }
    }

    // MARK: Settle what cannot hold together

    mutating func settle() {
        let certainDates = drafts.indices.filter { drafts[$0].isDate && drafts[$0].certain }
        if certainDates.count > 1 { for n in certainDates { drafts[n].reason = .conflicting } }
        let shots = drafts.indices.filter { drafts[$0].certain && drafts[$0].payloads == [.kind(.screenshot)] }
        let noShots = drafts.indices.filter { drafts[$0].certain && drafts[$0].payloads == [.excludeScreenshots] }
        if !shots.isEmpty, !noShots.isEmpty { for n in shots + noShots { drafts[n].reason = .conflicting } }
        // A sort replaces ranking by the picture: only when nothing is left to rank by.
        let sorts = drafts.indices.filter { drafts[$0].isSort }
        if !sorts.isEmpty {
            let provisional = result()
            let ids = Set(provisional.candidates.filter { c in
                c.confidence == .certain && !{ if case .sort = c.payload { true } else { false } }()
            }.map(\.id))
            let q = provisional.projection(accepting: ids.union(provisional.candidates.filter { if case .sort = $0.payload { true } else { false } }.map(\.id)))
            if !q.visualText.isEmpty || q.accepted.isEmpty { for n in sorts { drafts[n].reason = .needsVisualText } }
        }
    }

    func result() -> Interpretation {
        var out: [Candidate] = []
        var group = 0
        for d in drafts.sorted(by: { $0.span.lowerBound < $1.span.lowerBound }) {
            let range = tokens[d.span.lowerBound].range.lowerBound..<tokens[d.span.upperBound - 1].range.upperBound
            let g: Int? = d.payloads.count > 1 ? { group += 1; return group }() : nil
            let confidence: Candidate.Confidence = d.certain ? .certain : .suggested
            for p in d.payloads {
                out.append(Candidate(id: out.count + 1, range: range, payload: p, confidence: confidence,
                                     reason: d.payloads.count > 1 && d.reason == .certain ? .alternatives : d.reason, group: g, removesText: d.removesText))
            }
        }
        // Words between a quote mark and the next one; a lone mark (12" pizza) quotes nothing.
        var quoted = Set<Int>()
        var k = 0
        while k < tokens.count {
            guard tokens[k].kind == .quote, let close = closingQuote(after: k) else { k += 1; continue }
            quoted.formUnion((k + 1)..<close)
            k = close + 1
        }
        let segments = tokens.indices.map { segment(tokens[$0], quoted: quoted.contains($0)) }
        return Interpretation(text: text, candidates: out, segments: segments)
    }

    func segment(_ t: Token, quoted: Bool) -> Interpretation.Segment {
        let role: Interpretation.Segment.Role
        if (t.isWord && Lexicon.mediaNouns.contains(t.key) && !quoted) || t.kind == .quote {
            role = .dropped
        } else if !t.isWord || Lexicon.stop.contains(t.key) || Lexicon.commandFillers.contains(t.key) || Lexicon.articles.contains(t.key) {
            role = .edge
        } else {
            role = .word
        }
        // A sign the tokenizer trimmed off a number ("-30 degrees") is part of what the person searches for.
        if t.isWord, t.text.first?.isNumber == true, t.range.lowerBound > text.startIndex {
            let before = text.index(before: t.range.lowerBound)
            if text[before] == "-", before == text.startIndex || text[text.index(before: before)].isWhitespace {
                return Interpretation.Segment(range: before..<t.range.upperBound, text: "-" + t.text, role: role)
            }
        }
        return Interpretation.Segment(range: t.range, text: t.text, role: role)
    }
}
