public import Foundation
public import PoolProfile

/// How each trait of the catalog is read from the evidence: which signals it reads, over how long, and
/// whether a library that shows nothing is a "no" or an unknown.
enum ProfileRecipe {
    /// Weeks a trait about the present reads: two years.
    static let recent = 0..<104
    /// Days with photos a window must hold before anything is said.
    static let minimumDays = 30
    /// Weeks with photos the last half year must hold before a pet can be called new.
    static let minimumRecentWeeks = 8
    /// Days whose country must be known before `travel.abroad` is given.
    static let minimumLocatedDays = 20

    /// Traits for which a library that never shows the thing is evidence that it does not hold.
    static let absenceCounts: Set<String> = ["pets.dog", "pets.cat", "food.coffee", "fitness.hiking"]

    /// The weeks a trait reads: three years for the countries, the last half year and the year before it for a
    /// new pet, two years for everything else.
    static func window(of trait: ProfileTrait) -> Range<Int> {
        switch trait.id {
        case "travel.abroad": 0..<ProfileEvidence.window
        case "pets.new": 0..<78
        default: recent
        }
    }

    /// The weeks that must be read before a trait may say that something does not show: the most recent year for
    /// the two-year traits, since a year without it is a fair "no" and a 50,000-photo library takes minutes to
    /// reach two years back; the whole window where the older part is the point (a trip, a pet from before).
    static func settling(of trait: ProfileTrait) -> Range<Int> {
        let window = window(of: trait)
        return window == recent ? 0..<52 : window
    }

    /// Every signal the catalog's traits read.
    static func signals(of catalog: ProfileCatalog) -> [String] {
        catalog.traits.flatMap { trait -> [String] in
            switch trait.id {
            case "pets.new", "travel.abroad": []
            default: trait.kind.options.isEmpty || trait.id == "lifestyle.nature" ? [trait.id] : trait.kind.options.map { "\(trait.id).\($0.id)" }
            }
        }
    }
}

extension ProfileEvidence {
    /// What the evidence says about each of `traits`, in their order, each with how much of its own window
    /// `coverage` says is indexed. A value that says something shows is given as soon as it does. One that rests on
    /// something not showing (a "no", the lowest level, no evidence, too few days, no country, a pet called new) is `stillIndexing`
    /// until the most recent year is covered (the whole window for travel abroad and a new pet): reading further
    /// back can only add to what shows. Once the index has nothing left to embed and too many of those photos
    /// could not be embedded, it is `tooFewPhotos` instead, for good. So is every value `stillIndexing` while
    /// what is indexed is not one recent stretch: photos a pass was told to start with are picked by what they show.
    ///
    /// Until the most recent year is covered, a two-year trait is worked out as if the part of that year not yet
    /// read showed nothing: its days with photos are counted up by the share of the year read. A week beside
    /// someone's dog at the top of the library would otherwise read "likely" and fall as the year is read.
    ///
    /// `today` is the start of the day the evidence counts its days back from, in `calendar`: an entry's evidence
    /// gives its first and last day and its months by them.
    public func entries(for traits: [ProfileTrait], coverage: IndexCoverage, today: Date, calendar: Calendar) -> [PhotoProfile.Entry] {
        traits.map { trait in
            let window = ProfileRecipe.window(of: trait)
            let settling = ProfileRecipe.settling(of: trait)
            // Once nothing is left to embed, what was not read never will be, and it is not taken to show nothing.
            let unread = coverage.covers(settling) || coverage.isComplete ? 1 : 1 / max(coverage.share(within: settling), 0.01)
            var (value, examples) = value(of: trait, unread: unread)
            if !coverage.covers(settling), !coverage.isOneStretch || Self.restsOnAbsence(value, of: trait) {
                (value, examples) = (.unknown(coverage.isComplete ? .tooFewPhotos : .stillIndexing), [])
            }
            let counted = evidence(of: trait, today: today, calendar: calendar)
            return PhotoProfile.Entry(
                trait: trait, value: value, coverage: coverage.share(within: window), isSettled: coverage.isSettled(window), examples: examples,
                evidence: counted.whole, optionEvidence: counted.options,
            )
        }
    }

    /// The days that show a trait's signals, counted: the trait's as a whole and each option's.
    private func evidence(of trait: ProfileTrait, today: Date, calendar: Calendar) -> (whole: PhotoProfile.Evidence?, options: [String: PhotoProfile.Evidence]) {
        guard trait != .newPet, trait != .travelsAbroad else { return (nil, [:]) }
        let window = ProfileRecipe.recent
        let active = activeDays(within: window).count
        func counted(_ days: Set<Int>) -> PhotoProfile.Evidence {
            let dates = days.compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
            let months = Set(dates.map { calendar.dateComponents([.year, .month], from: $0) })
            return PhotoProfile.Evidence(days: days.count, activeDays: active, months: months.count, first: dates.min(), last: dates.max())
        }
        func days(_ name: String) -> Set<Int> {
            head.index(of: name).map { Set(showing($0, within: window).map(\.daysAgo)) } ?? []
        }
        let options = trait.kind.options
        if options.isEmpty || trait.id == "lifestyle.nature" { return (counted(days(trait.id)), [:]) }
        let byOption = Dictionary(uniqueKeysWithValues: options.map { ($0.id, days("\(trait.id).\($0.id)")) })
        return (counted(byOption.values.reduce(into: Set<Int>()) { $0.formUnion($1) }), byOption.mapValues(counted))
    }

    private static func restsOnAbsence(_ value: ProfileValue, of trait: ProfileTrait) -> Bool {
        switch value {
        case .unknown(let reason): reason != .stillIndexing
        case .probability(let probability): trait == .newPet || probability < 0.5
        case .selection(let selection): selection.isEmpty
        case .level(let level): level == trait.kind.options.first?.id
        case .choice(let choice): (choice[ProfileValue.noneKey] ?? 0) > 0.5
        }
    }

    /// `unread` is how many times more days with photos the trait's settling window holds than were read: 1 once
    /// it is covered.
    private func value(of trait: ProfileTrait, unread: Double) -> (ProfileValue, [String]) {
        let recent = ProfileRecipe.recent
        if trait.id == "travel.abroad" { return (abroad(), []) }
        guard activeDays(within: recent).count >= ProfileRecipe.minimumDays else { return (.unknown(.tooFewPhotos), []) }
        if trait.id == "pets.new" { return newPet() }
        let countsAbsence = ProfileRecipe.absenceCounts.contains(trait.id)
        switch trait.kind {
        case .yesNo:
            guard let signal = head.index(of: trait.id) else { return (.unknown(.noEvidence), []) }
            let read = reading(signal, within: recent, unread: unread)
            guard read.units > 0 || countsAbsence else { return (.unknown(.noEvidence), []) }
            return (.probability(read.probability), read.examples)
        case .anyOf(let options):
            var likely = [(id: String, read: Reading)]()
            for option in options {
                guard let signal = head.index(of: "\(trait.id).\(option.id)") else { continue }
                let read = reading(signal, within: recent, unread: unread)
                if read.probability >= 0.5 { likely.append((option.id, read)) }
            }
            guard !likely.isEmpty || countsAbsence else { return (.unknown(.noEvidence), []) }
            likely.sort { ($0.read.odds, $0.read.units, $1.id) > ($1.read.odds, $1.read.units, $0.id) }
            // One dish alone can stand in for where someone is from: at least two, and the three clearest.
            if trait == .cuisines {
                guard likely.count >= 2 else { return (.unknown(.noEvidence), []) }
                likely = Array(likely.prefix(3))
            }
            return (.selection(Dictionary(uniqueKeysWithValues: likely.map { ($0.id, $0.read.probability) })), likely.flatMap { $0.read.examples.prefix(2) })
        case .oneOf(let options):
            let reads = options.compactMap { option in head.index(of: "\(trait.id).\(option.id)").map { (option.id, reading($0, within: recent, unread: unread)) } }
            let total = reads.reduce(0) { $0 + $1.1.units }
            guard total > 0, let clearest = reads.map(\.1.probability).max() else { return (.unknown(.noEvidence), []) }
            var choice = Dictionary(uniqueKeysWithValues: reads.map { ($0.0, clearest * Double($0.1.units) / Double(total)) })
            choice[ProfileValue.noneKey] = 1 - clearest
            return (.choice(choice), reads.sorted { $0.1.units > $1.1.units }.flatMap { $0.1.examples.prefix(2) })
        case .level(let levels):
            guard let signal = head.index(of: trait.id), levels.count == 4 else { return (.unknown(.noEvidence), []) }
            let shown = showing(signal, within: recent)
            let share = Double(shown.count) / (Double(activeDays(within: recent).count) * unread)
            let level = share < 0.1 ? 0 : share < 0.3 ? 1 : share < 0.6 ? 2 : 3
            return (.level(levels[level].id), examples(shown))
        }
    }

    struct Reading {
        /// The days or weeks that show the signal, as the signal counts.
        var units: Int
        /// The log odds that the trait holds, and the probability they give.
        var odds: Double
        var probability: Double
        var examples: [String]
    }

    /// How likely the signal's trait holds, from the days or weeks that show it among those with photos: what a
    /// holder's library would show against what anyone's would, as two beta-binomial rates. The days or weeks with
    /// photos are counted `unread` times over: the part of the window not read yet, taken to show nothing.
    func reading(_ signal: Int, within weeks: Range<Int>, unread: Double = 1) -> Reading {
        let shown = showing(signal, within: weeks)
        let rates = head.signals[signal]
        let active = activeDays(within: weeks)
        let (k, read): (Double, Double) = switch rates.unit {
        case .day: (Double(shown.count), Double(active.count))
        case .week: (Double(Set(shown.map { $0.daysAgo / 7 }).count), Double(Set(active.map { $0 / 7 }).count))
        }
        let n = max(read * unread, k)
        func evidence(_ rate: ProfileHead.Rate) -> Double {
            lgamma(k + rate.a) + lgamma(n - k + rate.b) - lgamma(n + rate.a + rate.b) - lgamma(rate.a) - lgamma(rate.b) + lgamma(rate.a + rate.b)
        }
        let prior = min(max(rates.prior, 0.001), 0.999)
        let odds = log(prior / (1 - prior)) + evidence(rates.holder) - evidence(rates.other)
        return Reading(units: Int(k), odds: odds, probability: 1 / (1 + exp(-min(max(odds, -30), 30))), examples: examples(shown))
    }

    /// The clearest photos of up to six different days.
    private func examples(_ shown: [(daysAgo: Int, hit: Hit)]) -> [String] {
        shown.sorted { ($0.hit.margin, $1.daysAgo) > ($1.hit.margin, $0.daysAgo) }.prefix(6).map(\.hit.id)
    }

    /// A dog or a cat that shows in the last half year and did not in the year before it. A pet that was already
    /// there does not hide another that is new.
    private func newPet() -> (ProfileValue, [String]) {
        let (lately, before) = (0..<26, 26..<78)
        func weeks(_ range: Range<Int>) -> Int { Set(activeDays(within: range).map { $0 / 7 }).count }
        guard weeks(lately) >= ProfileRecipe.minimumRecentWeeks, weeks(before) >= 12 else { return (.unknown(.tooFewPhotos), []) }
        let pets = ["pets.dog", "pets.cat"].compactMap(head.index(of:))
        let arrived = pets.filter { reading($0, within: before).probability < 0.5 }.map { reading($0, within: lately) }
        guard let newest = arrived.max(by: { $0.odds < $1.odds }) else { return (.probability(pets.isEmpty ? 0.5 : 0.05), []) }
        return (.probability(newest.probability), newest.examples)
    }

    /// Whether the last three years' photos come from more than one country: two or more weeks away from the
    /// country most of them were taken in. Only the count of countries is read; none is named.
    private func abroad() -> ProfileValue {
        var weeksByCountry = [String: Set<Int>]()
        var located = 0
        for (daysAgo, day) in days where !day.countries.isEmpty {
            located += 1
            for country in day.countries { weeksByCountry[country, default: []].insert(daysAgo / 7) }
        }
        guard located >= ProfileRecipe.minimumLocatedDays else { return .unknown(.needsLocation) }
        let home = weeksByCountry.max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key
        let away = weeksByCountry.filter { $0.key != home }.values.reduce(into: Set<Int>()) { $0.formUnion($1) }.count
        return .probability(away >= 2 ? 0.95 : away == 1 ? 0.5 : 0.1)
    }
}
