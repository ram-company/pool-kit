import Foundation
import PoolSearch

typealias Reading = (from: Date?, to: Date?)

struct DateMatch {
    /// Tokens read, which no other rule may read again.
    var claim: Range<Int>
    /// Tokens whose characters are the candidate's range and leave the visual text when accepted.
    var span: Range<Int>
    var readings: [Reading]
    var reason: Candidate.Reason
    var removesText = true
    var isYear = false
    var certain: Bool { reason == .certain && readings.count == 1 }
}

enum Season { case spring, summer, autumn, winter }

/// The date grammar over one tokenized text. Calendar, clock and hemisphere are injected.
struct DateGrammar {
    let tokens: [Token]
    let claimed: [Bool]
    let calendar: Calendar
    let now: Date
    /// The person's hemisphere first; both when the text names a place in the other one.
    let hemispheres: [Hemisphere]
    let today: Date
    let tomorrow: Date
    let nowYear: Int

    init(tokens: [Token], claimed: [Bool], context: InterpretationContext, hemispheres: [Hemisphere]) {
        self.tokens = tokens
        self.claimed = claimed
        calendar = context.calendar
        now = context.now
        self.hemispheres = hemispheres
        today = context.calendar.startOfDay(for: context.now)
        tomorrow = context.calendar.date(byAdding: .day, value: 1, to: today)!
        nowYear = context.calendar.component(.year, from: context.now)
    }

    // MARK: Lexicon

    static let monthWords: [String: Int] = {
        var m: [String: Int] = [:]
        let en = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        let abbr = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        let de = ["januar", "februar", "marz", "april", "mai", "juni", "juli", "august", "september", "oktober", "november", "dezember"]
        for (i, w) in en.enumerated() { m[w] = i + 1 }
        for (i, w) in abbr.enumerated() { m[w] = i + 1 }
        for (i, w) in de.enumerated() { m[w] = i + 1 }
        m["sept"] = 9; m["janner"] = 1; m["marzen"] = 3
        let ru = [["январь", "января", "январе"], ["февраль", "февраля", "феврале"], ["март", "марта", "марте"], ["апрель", "апреля", "апреле"], ["май", "мая", "мае"],
                  ["июнь", "июня", "июне"], ["июль", "июля", "июле"], ["август", "августа", "августе"], ["сентябрь", "сентября", "сентябре"], ["октябрь", "октября", "октябре"],
                  ["ноябрь", "ноября", "ноябре"], ["декабрь", "декабря", "декабре"]]
        for (i, forms) in ru.enumerated() { for f in forms { m[f] = i + 1 } }
        return m
    }()
    /// Month words that are also ordinary words or names: a date only with a number or a time word next to them.
    static let ambiguousMonths: Set<String> = ["may", "march", "mar", "jan", "jun", "april", "june", "august", "aug", "mai", "мая", "май"]
    static let seasonWords: [String: Season] = [
        "spring": .spring, "summer": .summer, "fall": .autumn, "autumn": .autumn, "winter": .winter,
        "fruhling": .spring, "fruhjahr": .spring, "sommer": .summer, "herbst": .autumn,
        "весна": .spring, "весной": .spring, "весну": .spring, "весны": .spring, "весне": .spring,
        "лето": .summer, "летом": .summer, "лета": .summer, "лете": .summer,
        "осень": .autumn, "осенью": .autumn, "осени": .autumn,
        "зима": .winter, "зимой": .winter, "зиму": .winter, "зимы": .winter, "зиме": .winter,
    ]
    static let units: [String: Calendar.Component] = [
        "day": .day, "days": .day, "week": .weekOfYear, "weeks": .weekOfYear, "month": .month, "months": .month, "year": .year, "years": .year,
        "tag": .day, "tage": .day, "tagen": .day, "tages": .day, "woche": .weekOfYear, "wochen": .weekOfYear, "monat": .month, "monate": .month, "monaten": .month, "monats": .month,
        "jahr": .year, "jahre": .year, "jahren": .year, "jahres": .year,
        "день": .day, "дня": .day, "дней": .day, "неделя": .weekOfYear, "недели": .weekOfYear, "неделю": .weekOfYear, "недель": .weekOfYear, "неделе": .weekOfYear,
        "месяц": .month, "месяца": .month, "месяцев": .month, "месяце": .month, "год": .year, "года": .year, "лет": .year, "году": .year,
    ]
    static let numberWords: [String: Int] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "twelve": 12,
        "ein": 1, "eine": 1, "einem": 1, "einer": 1, "einen": 1, "zwei": 2, "drei": 3, "vier": 4, "funf": 5, "sechs": 6, "zehn": 10,
        "один": 1, "одна": 1, "одну": 1, "два": 2, "две": 2, "три": 3, "четыре": 4, "пять": 5, "десять": 10,
    ]
    static let lastWords: Set<String> = ["last", "previous", "letzte", "letzten", "letztes", "letzter", "letztem", "vergangene", "vergangenen", "vergangenes", "vorige", "vorigen", "voriges",
                                         "прошлой", "прошлым", "прошлом", "прошлый", "прошлую", "прошлого", "прошлая", "прошлое", "прошлые", "прошлых"]
    static let rollingWords: Set<String> = ["past", "последние", "последний", "последнюю", "последних", "последнее"]
    static let thisWords: Set<String> = ["this", "current", "diese", "diesen", "dieses", "diesem", "dieser", "этой", "этим", "этом", "этот", "эту", "это", "этого", "эти", "этих", "текущем", "текущий"]
    static let agoWords: Set<String> = ["ago", "назад"]
    /// Time words that make a nearby year or month a date: "in 2023", "aus 2019", "в 2022".
    static let temporalPreps: Set<String> = ["in", "from", "during", "of", "on", "im", "am", "aus", "von", "vom", "в", "во", "на", "за", "since", "seit", "throughout", "til"]
    static let yearWordsAfter: Set<String> = ["год", "года", "году", "г", "гг"]
    static let weekendWords: Set<String> = ["weekend", "wochenende", "выходных", "выходные", "выходными"]
    static let weekdays: [String: Int] = [ // Calendar weekday: 1 = Sunday
        "sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7,
        "sonntag": 1, "montag": 2, "dienstag": 3, "mittwoch": 4, "donnerstag": 5, "freitag": 6, "samstag": 7, "sonnabend": 7,
        "воскресенье": 1, "понедельник": 2, "вторник": 3, "среду": 4, "среда": 4, "четверг": 5, "пятницу": 6, "пятница": 6, "субботу": 7, "суббота": 7,
    ]

    enum Holiday { case christmas, christmasRU, newYearsEve, newYear, halloween, easter, easterRU, thanksgiving, valentine }

    // MARK: Calendar helpers

    func day(_ y: Int, _ m: Int, _ d: Int) -> Date? {
        guard (1...12).contains(m), (1...31).contains(d), let date = calendar.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return c.year == y && c.month == m && c.day == d ? date : nil
    }
    func add(_ d: Date, _ c: Calendar.Component, _ n: Int) -> Date { calendar.date(byAdding: c, value: n, to: d)! }
    func dayRange(_ d: Date) -> Reading { (d, add(d, .day, 1)) }
    func monthRange(_ y: Int, _ m: Int) -> Reading? { day(y, m, 1).map { ($0, add($0, .month, 1)) } }
    func yearRange(_ y: Int) -> Reading? { day(y, 1, 1).map { ($0, add($0, .year, 1)) } }
    func period(_ c: Calendar.Component, containing d: Date) -> Reading {
        let i = calendar.dateInterval(of: c, for: d)!
        return (i.start, i.end)
    }

    func startMonth(_ s: Season, _ h: Hemisphere) -> Int {
        switch (s, h) {
        case (.spring, .northern), (.autumn, .southern): 3
        case (.summer, .northern), (.winter, .southern): 6
        case (.autumn, .northern), (.spring, .southern): 9
        case (.winter, .northern), (.summer, .southern): 12
        }
    }
    func seasonRange(_ y: Int, _ start: Int) -> Reading? { day(y, start, 1).map { ($0, add($0, .month, 3)) } }

    /// A reading that has not started is no use for photos; one that runs past today is cut at tomorrow.
    func usable(_ r: Reading) -> Reading? {
        if let f = r.from, f >= tomorrow { return nil }
        if let f = r.from, let t = r.to, f >= t { return nil }
        if let t = r.to, t > tomorrow { return (r.from, tomorrow) }
        return r
    }

    func easter(_ y: Int) -> Date? {
        let a = y % 19, b = y / 100, c = y % 100, d = b / 4, e = b % 4, f = (b + 8) / 25, g = (b - f + 1) / 3
        let h = (19 * a + b - d - g + 15) % 30, i = c / 4, k = c % 4, l = (32 + 2 * e + 2 * i - h - k) % 7, m = (a + 11 * h + 22 * l) / 451
        return day(y, (h + l - 7 * m + 114) / 31, ((h + l - 7 * m + 114) % 31) + 1)
    }
    func orthodoxEaster(_ y: Int) -> Date? {
        let a = y % 4, b = y % 7, c = y % 19, d = (19 * c + 15) % 30, e = (2 * a + 4 * b - d + 34) % 7
        let month = (d + e + 114) / 31, dd = ((d + e + 114) % 31) + 1
        return day(y, month, dd).map { add($0, .day, 13) } // Julian to Gregorian, 1900–2099
    }
    func thanksgiving(_ y: Int) -> Date? {
        guard let first = day(y, 11, 1) else { return nil }
        let wd = calendar.component(.weekday, from: first)
        return add(first, .day, (5 - wd + 7) % 7 + 21)
    }

    /// The windows a holiday in year `y` may mean (wider than the day, so parties around it count).
    func holidayReadings(_ h: Holiday, _ y: Int) -> [Reading] {
        func window(_ d: Date?, _ before: Int, _ after: Int) -> Reading? { d.map { (add($0, .day, -before), add($0, .day, after)) } }
        let r: [Reading?]
        switch h {
        case .christmas: r = [day(y, 12, 1).flatMap { s in day(y + 1, 1, 8).map { (s, $0) } }]
        case .christmasRU: r = [day(y, 12, 1).flatMap { s in day(y + 1, 1, 8).map { (s, $0) } }, day(y, 1, 1).flatMap { s in day(y, 1, 15).map { (s, $0) } }]
        case .newYearsEve: r = [day(y, 12, 24).flatMap { s in day(y + 1, 1, 3).map { (s, $0) } }]
        case .newYear: r = [day(y - 1, 12, 24).flatMap { s in day(y, 1, 3).map { (s, $0) } }, day(y, 12, 24).flatMap { s in day(y + 1, 1, 3).map { (s, $0) } }]
        case .halloween: r = [day(y, 10, 15).flatMap { s in day(y, 11, 3).map { (s, $0) } }]
        case .easter: r = [window(easter(y), 14, 8)]
        case .easterRU: r = [window(easter(y), 14, 8), window(orthodoxEaster(y), 14, 8)]
        case .thanksgiving: r = [window(thanksgiving(y), 7, 4)]
        case .valentine: r = [day(y, 2, 7).flatMap { s in day(y, 2, 16).map { (s, $0) } }]
        }
        var out: [Reading] = []
        for x in r.compactMap({ $0 }) where !out.contains(where: { $0.from == x.from && $0.to == x.to }) { out.append(x) }
        return out
    }

    // MARK: Token access

    func key(_ k: Int) -> String? { k >= 0 && k < tokens.count && tokens[k].isWord && !claimed[k] ? tokens[k].key : nil }
    func year(_ k: Int) -> Int? {
        guard let s = key(k), s.count == 4, let y = Int(s), y >= 1900, y <= nowYear else { return nil }
        return y
    }
    func count(_ k: Int) -> Int? { key(k).flatMap { Int($0) ?? Self.numberWords[$0] } }

    func holiday(at i: Int) -> (Holiday, Int)? {
        guard let k = key(i) else { return nil }
        switch k {
        case "christmas", "xmas", "x-mas", "weihnachten", "weihnacht", "heiligabend":
            var len = 1
            if let n = key(i + 1), ["eve", "day"].contains(n) { len = 2 }
            return (.christmas, len)
        case "рождество", "рождества", "рождестве", "рождеству": return (.christmasRU, 1)
        case "silvester", "nye": return (.newYearsEve, 1)
        case "new":
            if let n = key(i + 1), ["year", "years", "year's"].contains(n) {
                if key(i + 2) == "eve" { return (.newYearsEve, 3) }
                return (.newYear, 2)
            }
            return nil
        case "neujahr": return (.newYear, 1)
        case "новый", "новым", "нового":
            if let n = key(i + 1), ["год", "годом", "года"].contains(n) { return (.newYear, 2) }
            return nil
        case "halloween", "хэллоуин", "хеллоуин": return (.halloween, 1)
        case "easter", "ostern": return (.easter, 1)
        case "пасха", "пасху", "пасхи", "пасхе": return (.easterRU, 1)
        case "thanksgiving": return (.thanksgiving, 1)
        case "valentine", "valentines", "valentinstag":
            if k != "valentinstag", key(i + 1) == "day" { return (.valentine, 2) }
            return k == "valentinstag" || tokens[i].possessive ? (.valentine, 1) : nil
        default: return nil
        }
    }

    // MARK: Matching

    /// The longest date expression starting at token `i`, with a leading time word folded in.
    func match(at i: Int) -> DateMatch? {
        guard let k = key(i) else { return nil }

        // Ranges: "from March to May 2024", "between 2019 and 2021", "von 2019 bis 2021", "с марта по май 2024".
        if ["from", "between", "von", "vom", "zwischen", "с", "со", "между"].contains(k), let a = core(at: i + 1, cue: true), a.readings.count == 1,
           let sep = key(a.claim.upperBound), ["to", "and", "until", "till", "through", "bis", "und", "по", "и", "-", "–"].contains(sep),
           let b = core(at: a.claim.upperBound + 1, cue: true), b.readings.count == 1 {
            var start = a.readings[0], end = b.readings[0]
            let aMonth = a.claim.count == 1 && Self.monthWords[tokens[a.claim.lowerBound].key] != nil
            var reason: Candidate.Reason = (aMonth || a.reason == .certain || a.reason == .bareNumber) && (b.reason == .certain || b.reason == .bareNumber) ? .certain : .alternatives
            // A month whose year is said only at the end takes that year; crossing a year that way is ambiguous.
            if a.claim.count == 1, let am = Self.monthWords[tokens[a.claim.lowerBound].key], let endFrom = end.from {
                let y = calendar.component(.year, from: endFrom)
                if let r = monthRange(y, am) {
                    start = r
                    if r.from! >= endFrom { start = monthRange(y - 1, am) ?? r; reason = .alternatives }
                } else { return nil }
            }
            guard let f = start.from, let t = end.to, f < t, let r = usable((f, t)) else { return nil }
            let claim = i..<b.claim.upperBound
            return DateMatch(claim: claim, span: claim, readings: [r], reason: reason)
        }

        // Open ranges: "since 2020", "before 2020", "after 2020", "seit 2019", "до 2020 года", "с 2020 года".
        let isSince = ["since", "seit", "после", "after", "nach"].contains(k) || (["с", "со"].contains(k) && year(i + 1) != nil)
        let isBefore = ["before", "до", "vor"].contains(k)
        if isSince || isBefore, let c = core(at: i + 1), c.readings.count == 1, c.reason == .certain || c.reason == .bareNumber {
            if k == "vor", c.claim.count == 1, year(i + 1) == nil { return nil }
            let r = c.readings[0]
            let after = ["after", "nach", "после"].contains(k)
            let reading: Reading = isSince ? ((after ? r.to : r.from), nil) : (nil, r.from)
            guard let u = usable(reading) else { return nil }
            var end = c.claim.upperBound
            if let w = key(end), Self.yearWordsAfter.contains(w) { end += 1 }
            return DateMatch(claim: i..<end, span: i..<end, readings: [u], reason: .certain)
        }

        // Rolling windows: "the past 3 months", "last 2 weeks", "in den letzten 3 Tagen", "за последние 3 месяца", "past year".
        var j = i
        var hadArticle = false
        if ["the", "in", "over", "during", "den", "die", "der", "за", "within"].contains(k) {
            j += 1
            if let a = key(j), ["the", "den", "die"].contains(a) { j += 1 }
            hadArticle = true
        }
        if let w = key(j), Self.rollingWords.contains(w) || (Self.lastWords.contains(w) && (hadArticle || count(j + 1) != nil && Self.units[key(j + 1) ?? ""] == nil)) {
            var n = 1, u = j + 1
            if let c = count(u), Self.units[key(u + 1) ?? ""] != nil { n = c; u += 1 }
            if let unit = key(u).flatMap({ Self.units[$0] }), n > 0, n <= 100, hadArticle || Self.rollingWords.contains(key(j)!) || n > 1 || count(j + 1) != nil {
                return DateMatch(claim: i..<(u + 1), span: i..<(u + 1), readings: [(add(today, unit, -n), tomorrow)], reason: .certain)
            }
        }

        // "3 days ago", "vor 3 Tagen", "3 дня назад", "неделю назад".
        if let n = count(i), let unit = key(i + 1).flatMap({ Self.units[$0] }), let agoWord = key(i + 2), Self.agoWords.contains(agoWord) {
            return ago(n, unit, i..<(i + 3))
        }
        if k == "vor", let n = count(i + 1), let unit = key(i + 2).flatMap({ Self.units[$0] }) { return ago(n, unit, i..<(i + 3)) }
        if let unit = Self.units[k], let a = key(i + 1), a == "назад" { return ago(1, unit, i..<(i + 2)) }

        // Core expressions, with a time word in front taken in: "in 2023", "im Mai 2024", "в 2023 году".
        if Self.temporalPreps.contains(k) || ["jahr", "year"].contains(k) {
            var s = i + 1
            if let a = key(s), ["the", "den", "dem", "jahr", "year", "jahre"].contains(a) { s += 1 }
            if let c = core(at: s, cue: true) {
                var m = c
                m.claim = i..<c.claim.upperBound
                if m.removesText { m.span = i..<c.span.upperBound }
                return m
            }
        }
        return core(at: i, cue: false)
    }

    func ago(_ n: Int, _ unit: Calendar.Component, _ claim: Range<Int>) -> DateMatch? {
        guard n > 0, n <= 1000 else { return nil }
        let back = add(today, unit, -n)
        if unit == .day { return DateMatch(claim: claim, span: claim, readings: [dayRange(back)], reason: .certain) }
        // "Two weeks ago" is roughly then, not exactly that calendar period.
        return DateMatch(claim: claim, span: claim, readings: [period(unit, containing: back)], reason: .alternatives)
    }

    /// An expression without a leading time word. `cue`: a time word stood right before it.
    func core(at i: Int, cue: Bool = false) -> DateMatch? {
        guard let k = key(i) else { return nil }
        func single(_ len: Int, _ r: Reading?, _ reason: Candidate.Reason = .certain) -> DateMatch? {
            guard let r, let u = usable(r) else { return nil }
            return DateMatch(claim: i..<(i + len), span: i..<(i + len), readings: [u], reason: reason)
        }
        var yearAfter = 0
        if let w = key(i + 1), Self.yearWordsAfter.contains(w) { yearAfter = 1 }

        // Numeric dates. `\d` matches any script's digits, which `Int` does not read.
        if let m = k.wholeMatch(of: /(\d{4})-(\d{1,2})-(\d{1,2})/), let y = Int(m.1), let mo = Int(m.2), let d = Int(m.3) {
            return single(1, day(y, mo, d).map(dayRange))
        }
        if let m = k.wholeMatch(of: /(\d{1,2})\.(\d{1,2})\.(\d{4})/), let d = Int(m.1), let mo = Int(m.2), let y = Int(m.3) {
            return single(1, day(y, mo, d).map(dayRange))
        }
        if let m = k.wholeMatch(of: /(\d{1,2})\/(\d{1,2})\/(\d{4})/), let a = Int(m.1), let b = Int(m.2), let y = Int(m.3) {
            let monthFirst = day(y, a, b).map(dayRange), dayFirst = day(y, b, a).map(dayRange)
            if a <= 12, b <= 12, a != b {
                let rs = [monthFirst, dayFirst].compactMap { $0 }.compactMap(usable)
                return rs.isEmpty ? nil : DateMatch(claim: i..<(i + 1), span: i..<(i + 1), readings: rs, reason: .alternatives)
            }
            return single(1, monthFirst ?? dayFirst)
        }
        if let m = k.wholeMatch(of: /(\d{4})[-–](\d{4})/), let a = Int(m.1), let b = Int(m.2), a <= b, a >= 1900, a <= nowYear {
            return single(1, day(a, 1, 1).flatMap { s in day(b + 1, 1, 1).map { (s, $0) } }, cue ? .certain : .bareNumber)
        }
        // Decades: "the 1990s", "90s", "90er", "90-х". Without a time word they are a style ("90s party").
        if let m = k.wholeMatch(of: /'?(\d{2,4})(?:s|er|ern|-х|-е|-x|х)/), let v = Int(m.1) {
            guard cue else { return nil }
            if v >= 1900, v % 10 == 0 { return single(1, day(v, 1, 1).flatMap { s in day(v + 10, 1, 1).map { (s, $0) } }) }
            if v < 100, v % 10 == 0 {
                let old = day(1900 + v, 1, 1).flatMap { s in day(1910 + v, 1, 1).map { (s, $0) } }
                let new = day(2000 + v, 1, 1).flatMap { s in day(2010 + v, 1, 1).map { (s, $0) } }.flatMap(usable)
                if let new { return DateMatch(claim: i..<(i + 1), span: i..<(i + 1), readings: [old!, new], reason: .alternatives) }
                return single(1, old)
            }
            return nil
        }

        // Single days.
        switch k {
        case "yesterday", "gestern", "вчера": return single(1, dayRange(add(today, .day, -1)))
        case "today", "tonight", "heute", "сегодня", "heute abend": return single(1, dayRange(today))
        case "vorgestern", "позавчера": return single(1, dayRange(add(today, .day, -2)))
        default: break
        }
        if k == "day", key(i + 1) == "before", key(i + 2) == "yesterday" { return single(3, dayRange(add(today, .day, -2))) }
        if k == "this", let n = key(i + 1), ["morning", "afternoon", "evening"].contains(n) { return single(2, dayRange(today)) }

        // "last/this" + unit, weekend, season, month, holiday, weekday.
        let isLast = Self.lastWords.contains(k), isThis = Self.thisWords.contains(k)
        if isLast || isThis, let w = key(i + 1) {
            if let unit = Self.units[w] {
                if isThis { return single(2, (period(unit, containing: today).from, tomorrow)) }
                switch unit {
                case .day: return single(2, dayRange(add(today, .day, -1)))
                case .year: return single(2, period(.year, containing: add(today, .year, -1)))
                default:
                    // The calendar period and the rolling one ("the past week") both: it hides neither reading.
                    let calendarPeriod = period(unit, containing: add(today, unit, -1))
                    return single(2, (min(calendarPeriod.from!, add(today, unit, -1)), tomorrow))
                }
            }
            if Self.weekendWords.contains(w) {
                let inWeekend = calendar.isDateInWeekend(today)
                guard let last = calendar.nextWeekend(startingAfter: today, direction: .backward) else { return nil }
                let r: Reading = (calendar.startOfDay(for: last.start), calendar.startOfDay(for: last.end) == last.end ? last.end : add(calendar.startOfDay(for: last.end), .day, 1))
                return single(2, r, isLast && !inWeekend ? .certain : .alternatives)
            }
            if let s = Self.seasonWords[w] { return season(s, last: isLast, claim: i..<(i + 2)) }
            if let m = Self.monthWords[w] { return single(2, recentMonth(m, ended: isLast), .alternatives) }
            if let (h, len) = holiday(at: i + 1) {
                let ru = h == .christmasRU || h == .easterRU || h == .newYear
                guard let r = recentHoliday(h, ended: true) else { return nil }
                var m = DateMatch(claim: i..<(i + 1 + len), span: i..<(i + 1 + len), readings: r, reason: isLast && !ru && r.count == 1 ? .certain : .alternatives)
                m.removesText = false
                return m
            }
            if let wd = Self.weekdays[w] { return single(2, recentWeekday(wd), .alternatives) }
            return nil
        }

        // Holidays: with a year the window is certain; without one it is a suggestion. The name stays visual text.
        if let (h, len) = holiday(at: i) {
            var y: Int?, yearAt = i + len
            if let yy = year(i + len) { y = yy } else if key(i + len) == "of", let yy = year(i + len + 1) { y = yy; yearAt = i + len + 1 }
            if let y {
                let rs = holidayReadings(h, y).compactMap(usable)
                guard !rs.isEmpty else { return nil }
                return DateMatch(claim: i..<(yearAt + 1), span: (yearAt)..<(yearAt + 1), readings: rs, reason: rs.count == 1 ? .certain : .alternatives)
            }
            guard let rs = recentHoliday(h, ended: false) else { return nil }
            var m = DateMatch(claim: i..<(i + len), span: i..<(i + len), readings: rs, reason: .alternatives)
            m.removesText = false
            return m
        }
        if let y = year(i), let (h, len) = holiday(at: i + 1) {
            let rs = holidayReadings(h, y).compactMap(usable)
            guard !rs.isEmpty else { return nil }
            return DateMatch(claim: i..<(i + 1 + len), span: i..<(i + 1), readings: rs, reason: rs.count == 1 ? .certain : .alternatives)
        }

        // Seasons with a year, either order; a bare season is recurring and stays visual text.
        if let s = Self.seasonWords[k] {
            var y: Int?, len = 1
            if let yy = year(i + 1) { y = yy; len = 2 } else if ["of", "des"].contains(key(i + 1) ?? ""), let yy = year(i + 2) { y = yy; len = 3 }
            guard let y else { return nil }
            if let w = key(i + len), Self.yearWordsAfter.contains(w) { len += 1 }
            return seasonOfYear(s, y, claim: i..<(i + len))
        }
        if let y = year(i), let w = key(i + 1), let s = Self.seasonWords[w] { return seasonOfYear(s, y, claim: i..<(i + 2)) }

        // Months: "May 2024", "14 May 2024", "May 14, 2024", "14. Mai 2024", "в мае 2024", "мая 2024 года".
        if let m = Self.monthWords[k] {
            var len = 1
            var dd: Int?
            if let d = key(i + 1).flatMap({ Int($0) }), (1...31).contains(d) { dd = d; len = 2 }
            if i + len < tokens.count, !claimed[i + len], tokens[i + len].key == "," { len += 1 }
            if let y = year(i + len) {
                len += 1
                if let w = key(i + len), Self.yearWordsAfter.contains(w) { len += 1 }
                if let dd { return single(len, day(y, m, dd).map(dayRange)) }
                return single(len, monthRange(y, m))
            }
            if dd != nil { return single(len, recentDay(m, dd!), .alternatives) }
            // A month alone: the most recent one, only as a suggestion, and only when it cannot be a word.
            guard cue || !Self.ambiguousMonths.contains(k) else { return nil }
            return single(1, recentMonth(m, ended: false), .alternatives)
        }
        if let d = Int(k), (1...31).contains(d), let mw = key(i + 1), let m = Self.monthWords[mw] {
            if let y = year(i + 2) {
                var len = 3
                if let w = key(i + 3), Self.yearWordsAfter.contains(w) { len += 1 }
                return single(len, day(y, m, d).map(dayRange))
            }
            return single(2, recentDay(m, d), .alternatives)
        }

        // Weekdays: "on monday", "am Freitag", "в пятницу".
        if let wd = Self.weekdays[k], cue { return single(1, recentWeekday(wd), .alternatives) }

        // A bare year: certain only next to a time word; model numbers, titles and prices look the same.
        if let y = year(i) {
            if yearAfter == 1 { var m = single(2, yearRange(y)); m?.isYear = true; return m }
            var m = single(1, yearRange(y), cue ? .certain : .bareNumber)
            m?.isYear = true
            return m
        }
        return nil
    }

    func season(_ s: Season, last: Bool, claim: Range<Int>) -> DateMatch? {
        var readings: [Reading] = []
        var certain = hemispheres.count == 1
        for h in hemispheres {
            let start = startMonth(s, h)
            var y = nowYear
            var r = seasonRange(y, start)!
            while r.from! > today { y -= 1; r = seasonRange(y, start)! }
            let inside = r.to! > today
            if last {
                if inside {
                    readings.append((r.from, tomorrow))
                    readings.append(seasonRange(y - 1, start)!)
                    certain = false
                } else { readings.append(r) }
            } else {
                if inside { readings.append((r.from, tomorrow)) } else if y == nowYear { readings.append(r) } else { readings.append(r); certain = false }
            }
        }
        let rs = dedupe(readings.compactMap(usable))
        guard !rs.isEmpty else { return nil }
        return DateMatch(claim: claim, span: claim, readings: rs, reason: certain && rs.count == 1 ? .certain : (hemispheres.count > 1 ? .hemisphere : .alternatives))
    }

    func seasonOfYear(_ s: Season, _ y: Int, claim: Range<Int>) -> DateMatch? {
        var readings: [Reading] = []
        for h in hemispheres {
            let start = startMonth(s, h)
            if start == 12 {
                // Winter (or a southern summer) crosses New Year: "winter 2024" can end or start in 2024.
                readings += [seasonRange(y, 12), seasonRange(y - 1, 12)].compactMap { $0 }
            } else if let r = seasonRange(y, start) { readings.append(r) }
        }
        let rs = dedupe(readings.compactMap(usable))
        guard !rs.isEmpty else { return nil }
        let reason: Candidate.Reason = rs.count == 1 ? .certain : (hemispheres.count > 1 ? .hemisphere : .alternatives)
        return DateMatch(claim: claim, span: claim, readings: rs, reason: reason)
    }

    func dedupe(_ rs: [Reading]) -> [Reading] {
        var out: [Reading] = []
        for r in rs where !out.contains(where: { $0.from == r.from && $0.to == r.to }) { out.append(r) }
        return out
    }

    func recentMonth(_ m: Int, ended: Bool) -> Reading? {
        var y = nowYear
        while let r = monthRange(y, m), r.from! > today || (ended && r.to! > today) { y -= 1 }
        return monthRange(y, m)
    }
    func recentDay(_ m: Int, _ d: Int) -> Reading? {
        for y in stride(from: nowYear, through: nowYear - 4, by: -1) { if let x = day(y, m, d), x <= today { return dayRange(x) } }
        return nil
    }
    func recentWeekday(_ wd: Int) -> Reading {
        var d = add(today, .day, -1)
        while calendar.component(.weekday, from: d) != wd { d = add(d, .day, -1) }
        return dayRange(d)
    }
    /// The day a holiday is named after; "last christmas" is the latest one whose day has passed.
    func coreDay(_ h: Holiday, _ y: Int) -> Date? {
        switch h {
        case .christmas: day(y, 12, 25)
        case .christmasRU: day(y, 12, 25)
        case .newYearsEve: day(y, 12, 31)
        case .newYear: day(y, 1, 1)
        case .halloween: day(y, 10, 31)
        case .easter, .easterRU: easter(y)
        case .thanksgiving: thanksgiving(y)
        case .valentine: day(y, 2, 14)
        }
    }
    func recentHoliday(_ h: Holiday, ended: Bool) -> [Reading]? {
        for y in stride(from: nowYear, through: nowYear - 2, by: -1) {
            if ended { guard let d = coreDay(h, y), d < today else { continue } }
            let rs = holidayReadings(h, y).filter { $0.from! <= today }
            if !rs.isEmpty { return rs.compactMap(usable) }
        }
        return nil
    }
}
