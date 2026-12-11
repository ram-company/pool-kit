internal import Foundation
public import PoolProfile

/// How each trait of the catalog is answered from the evidence: which signals it reads, over how long, and
/// whether a library that shows nothing is a "no" or an unknown.
enum ProfileRecipe {
    /// Weeks a trait about the present reads: two years.
    static let recent = 0..<104
    /// Days with photos a window must hold before anything is said.
    static let minimumDays = 30
    /// Photos the country of which must be known before `travel.abroad` is answered.
    static let minimumLocatedDays = 20

    /// Traits for which a library that never shows the thing is evidence that it does not hold.
    static let absenceCounts: Set<String> = ["pets.dog", "pets.cat", "pets.new", "food.coffee", "fitness.hiking"]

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
    /// What the evidence says about each of `traits`, in their order.
    public func answers(to traits: [ProfileTrait]) -> [ProfileDraft.Entry] {
        traits.map { trait in
            let (answer, examples) = answer(to: trait)
            return ProfileDraft.Entry(trait: trait, answer: answer, examples: examples)
        }
    }

    private func answer(to trait: ProfileTrait) -> (ProfileAnswer, [String]) {
        let recent = ProfileRecipe.recent
        if trait.id == "travel.abroad" { return (abroad(), []) }
        guard activeDays(within: recent).count >= ProfileRecipe.minimumDays else { return (.unknown(.tooFewPhotos), []) }
        if trait.id == "pets.new" { return newPet() }
        let countsAbsence = ProfileRecipe.absenceCounts.contains(trait.id)
        switch trait.kind {
        case .yesNo:
            guard let signal = head.index(of: trait.id) else { return (.unknown(.noEvidence), []) }
            let read = reading(signal, within: recent)
            guard read.weeks > 0 || countsAbsence else { return (.unknown(.noEvidence), []) }
            return (.probability(read.probability), read.examples)
        case .anyOf(let options):
            var likely = [(id: String, read: Reading)]()
            for option in options {
                guard let signal = head.index(of: "\(trait.id).\(option.id)") else { continue }
                let read = reading(signal, within: recent)
                if read.probability >= 0.5 { likely.append((option.id, read)) }
            }
            likely.sort { $0.read.probability > $1.read.probability }
            // One dish alone can stand in for where someone is from: at least two, and the three clearest.
            if trait == .cuisines {
                guard likely.count >= 2 else { return (.unknown(.noEvidence), []) }
                likely = Array(likely.prefix(3))
            }
            return (.selection(Dictionary(uniqueKeysWithValues: likely.map { ($0.id, $0.read.probability) })), likely.flatMap { $0.read.examples.prefix(2) })
        case .oneOf(let options):
            let reads = options.compactMap { option in head.index(of: "\(trait.id).\(option.id)").map { (option.id, reading($0, within: recent)) } }
            let total = reads.reduce(0) { $0 + $1.1.weeks }
            guard total > 0, let clearest = reads.map(\.1.probability).max() else { return (.unknown(.noEvidence), []) }
            var choice = Dictionary(uniqueKeysWithValues: reads.map { ($0.0, clearest * Double($0.1.weeks) / Double(total)) })
            choice[ProfileAnswer.noneKey] = 1 - clearest
            return (.choice(choice), reads.sorted { $0.1.weeks > $1.1.weeks }.flatMap { $0.1.examples.prefix(2) })
        case .level(let levels):
            guard let signal = head.index(of: trait.id), levels.count == 4 else { return (.unknown(.noEvidence), []) }
            let shown = showing(signal, within: recent)
            let share = Double(shown.count) / Double(activeDays(within: recent).count)
            let level = share < 0.1 ? 0 : share < 0.3 ? 1 : share < 0.6 ? 2 : 3
            return (.level(levels[level].id), examples(shown))
        }
    }

    struct Reading {
        /// Weeks that show the signal, and weeks with photos.
        var weeks: Int
        var active: Int
        var probability: Double
        var examples: [String]
    }

    /// How likely the signal's trait holds, from the weeks that show it among the weeks with photos: the weeks a
    /// holder's library would show against the weeks anyone's would, as two beta-binomial rates.
    func reading(_ signal: Int, within weeks: Range<Int>) -> Reading {
        let shown = showing(signal, within: weeks)
        let k = Double(Set(shown.map { $0.daysAgo / 7 }).count)
        let n = Double(Set(activeDays(within: weeks).map { $0 / 7 }).count)
        let rates = head.signals[signal]
        func evidence(_ rate: ProfileHead.Rate) -> Double {
            lgamma(k + rate.a) + lgamma(n - k + rate.b) - lgamma(n + rate.a + rate.b) - lgamma(rate.a) - lgamma(rate.b) + lgamma(rate.a + rate.b)
        }
        let prior = min(max(rates.prior, 0.001), 0.999)
        let odds = log(prior / (1 - prior)) + evidence(rates.holder) - evidence(rates.other)
        return Reading(weeks: Int(k), active: Int(n), probability: 1 / (1 + exp(-min(max(odds, -30), 30))), examples: examples(shown))
    }

    /// The clearest photos of up to six different days.
    private func examples(_ shown: [(daysAgo: Int, hit: Hit)]) -> [String] {
        shown.sorted { ($0.hit.margin, $1.daysAgo) > ($1.hit.margin, $0.daysAgo) }.prefix(6).map(\.hit.id)
    }

    /// A dog or a cat that shows in the last half year and did not in the year before it.
    private func newPet() -> (ProfileAnswer, [String]) {
        let (lately, before) = (0..<26, 26..<78)
        guard Set(activeDays(within: before).map { $0 / 7 }).count >= 12 else { return (.unknown(.tooFewPhotos), []) }
        let pets = ["pets.dog", "pets.cat"].compactMap(head.index(of:))
        let newest = pets.map { reading($0, within: lately) }.max { $0.probability < $1.probability }
        guard let newest else { return (.unknown(.noEvidence), []) }
        let wasThere = pets.contains { reading($0, within: before).probability >= 0.5 }
        return (.probability(wasThere ? min(newest.probability, 0.05) : newest.probability), wasThere ? [] : newest.examples)
    }

    /// Whether the last three years' photos come from more than one country: two or more weeks away from the
    /// country most of them were taken in. Only the count of countries is read; none is named.
    private func abroad() -> ProfileAnswer {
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
