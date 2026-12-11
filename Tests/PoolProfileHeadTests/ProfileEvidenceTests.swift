import PoolProfile
@_spi(PoolCLI) @testable import PoolProfileHead
import Testing

struct ProfileEvidenceTests {
    private func probability(_ answer: ProfileValue) -> Double? {
        if case .probability(let value) = answer { value } else { nil }
    }

    @Test func aDogAcrossManyWeeksIsVeryLikelyAndOneAfternoonOfSixtyPhotosIsNot() throws {
        var owner = ProfileEvidence.library()
        for week in 0..<40 { owner.add(["pets.dog"], daysAgo: week * 14) }
        #expect(try #require(probability(owner.answer(.dog))) > 0.95)

        var visitor = ProfileEvidence.library()
        for photo in 0..<60 { visitor.add(["pets.dog"], daysAgo: 100, id: "cafe-\(photo)") }
        #expect(try #require(probability(visitor.answer(.dog))) < 0.2)
    }

    @Test func aLibraryThatNeverShowsTheThingIsANoOnlyWhereAbsenceCounts() throws {
        let library = ProfileEvidence.library()
        #expect(try #require(probability(library.answer(.dog))) < 0.1)
        #expect(try #require(probability(library.answer(.coffee))) < 0.1)
        #expect(library.answer(.houseplants) == .unknown(.noEvidence))
        #expect(library.answer(.liveMusic) == .unknown(.noEvidence))
        #expect(library.answer(.travelStyle) == .unknown(.noEvidence))
        #expect(library.answer(.cuisines) == .unknown(.noEvidence))
        #expect(library.answer(.activities) == .unknown(.noEvidence))
        #expect(library.answer(.cultureOutings) == .unknown(.noEvidence))
    }

    @Test func tooFewDaysWithPhotosSayNothing() {
        var library = ProfileEvidence.library(days: 29)
        for day in 0..<29 { library.add(["pets.dog"], daysAgo: day * 3) }
        #expect(library.answer(.dog) == .unknown(.tooFewPhotos))
        #expect(library.answer(.timeInNature) == .unknown(.tooFewPhotos))
        #expect(library.answer(.activities) == .unknown(.tooFewPhotos))
    }

    @Test func photosOlderThanTheWindowAreNotRead() {
        var library = ProfileEvidence.library()
        for week in 0..<40 { library.add(["pets.dog"], daysAgo: ProfileEvidence.window * 7 + week * 7) }
        #expect(library.days.count == 200)
        #expect(!ProfileEvidence.reads(daysAgo: -1))
        #expect(!ProfileEvidence.reads(daysAgo: ProfileEvidence.window * 7))
    }

    @Test func aDayCountsOnlyWithAsManyPhotosAsTheSignalAsksFor() throws {
        var library = ProfileEvidence(head: try ProfileHead(json: Fixture.json(photos: 2)))
        for day in 0..<200 { library.add(daysAgo: day * 3) }
        for week in 0..<40 { library.add(["hobbies.live_music"], daysAgo: week * 14) }
        #expect(library.answer(.liveMusic) == .unknown(.noEvidence))
        for week in 0..<40 { library.add(["hobbies.live_music"], daysAgo: week * 14, id: "second-\(week)") }
        #expect(try #require(probability(library.answer(.liveMusic))) > 0.95)
    }

    @Test func oneDishAloneIsNotAnsweredAndTheThreeClearestAre() {
        var library = ProfileEvidence.library()
        for week in 0..<30 { library.add(["food.cuisines.tacos"], daysAgo: week * 14) }
        #expect(library.answer(.cuisines) == .unknown(.noEvidence))
        for week in 0..<20 { library.add(["food.cuisines.curry"], daysAgo: week * 14 + 1) }
        guard case .selection(let two) = library.answer(.cuisines) else { Issue.record("not a selection"); return }
        #expect(Set(two.keys) == ["tacos", "curry"])
        for (offset, dish) in ["pho", "burgers"].enumerated() {
            for week in 0..<(10 - offset * 3) { library.add(["food.cuisines.\(dish)"], daysAgo: week * 14 + 2 + offset) }
        }
        guard case .selection(let three) = library.answer(.cuisines) else { Issue.record("not a selection"); return }
        #expect(Set(three.keys) == ["tacos", "curry", "pho"])
    }

    @Test func aChoiceSplitsByTheWeeksEachOptionShowsAndKeepsNone() throws {
        var library = ProfileEvidence.library()
        for week in 0..<30 { library.add(["travel.style.mountains"], daysAgo: week * 21) }
        for week in 0..<10 { library.add(["travel.style.beach"], daysAgo: week * 21 + 7) }
        guard case .choice(let choice) = library.answer(.travelStyle) else { Issue.record("not a choice"); return }
        #expect(abs(choice.values.reduce(0, +) - 1) < 1e-9)
        #expect(try #require(choice["mountains"]) > 0.6)
        #expect(abs(try #require(choice["mountains"]) / (try #require(choice["beach"])) - 3) < 1e-6)
        #expect(try #require(choice[ProfileValue.noneKey]) < 0.1)
    }

    @Test(arguments: [(10, "rare"), (40, "some"), (100, "often"), (150, "mostly")])
    func timeInNatureIsTheShareOfDaysThatShowIt(days: Int, level: String) {
        var library = ProfileEvidence.library()
        for day in 0..<days { library.add(["lifestyle.nature"], daysAgo: day * 3) }
        #expect(library.answer(.timeInNature) == .level(level))
    }

    @Test func aPetIsNewOnlyWhenTheYearBeforeDidNotShowOne() throws {
        var library = ProfileEvidence.library()
        for week in 0..<20 { library.add(["pets.cat"], daysAgo: week * 7) }
        #expect(try #require(probability(library.answer(.newPet))) > 0.9)
        for week in 30..<60 { library.add(["pets.cat"], daysAgo: week * 7) }
        #expect(try #require(probability(library.answer(.newPet))) < 0.1)
        for week in 0..<60 { library.add(["pets.dog"], daysAgo: week * 7 + 2) }
        #expect(library.answer(.newPet) == .probability(0.05))
        #expect(ProfileEvidence.library(days: 60, every: 1).answer(.newPet) == .unknown(.tooFewPhotos))

        var quietLately = ProfileEvidence(head: Fixture.head)
        for day in 0..<120 { quietLately.add(daysAgo: 200 + day * 3) }
        #expect(quietLately.answer(.newPet) == .unknown(.tooFewPhotos))

        var secondPet = ProfileEvidence.library()
        for week in 0..<100 { secondPet.add(["pets.dog"], daysAgo: week * 7) }
        for week in 0..<20 { secondPet.add(["pets.cat"], daysAgo: week * 7 + 1) }
        #expect(try #require(probability(secondPet.answer(.newPet))) > 0.9)
    }

    @Test func abroadReadsOnlyHowManyCountriesThereAre() {
        #expect(ProfileEvidence.library().answer(.travelsAbroad) == .unknown(.needsLocation))
        var library = ProfileEvidence(head: Fixture.head)
        for day in 0..<60 { library.add(daysAgo: day * 3, country: "Georgia") }
        #expect(library.answer(.travelsAbroad) == .probability(0.1))
        library.add(daysAgo: 400, country: "Japan")
        #expect(library.answer(.travelsAbroad) == .probability(0.5))
        library.add(daysAgo: 420, country: "Japan")
        #expect(library.answer(.travelsAbroad) == .probability(0.95))
    }

    @Test func examplesAreTheClearestPhotosOfDifferentDays() {
        var library = ProfileEvidence.library()
        for week in 0..<10 {
            library.add(["pets.dog"], daysAgo: week * 14, id: "weak-\(week)", strength: 0.6)
            library.add(["pets.dog"], daysAgo: week * 14, id: "strong-\(week)", strength: Float16(1 + Float(week) / 10))
        }
        let examples = library.entries(for: [.dog], coverage: .whole)[0].examples
        #expect(examples == ["strong-9", "strong-8", "strong-7", "strong-6", "strong-5", "strong-4"])
    }

    @Test func coverageIsTheShareOfAWindowsListedPhotosThatHaveAVector() {
        let half = IndexCoverage.partial(364)
        #expect(half.share(within: 0..<52) == 1)
        #expect(half.share(within: 0..<104) == 0.5)
        #expect(abs(half.share(within: 0..<156) - 1.0 / 3) < 1e-9)
        #expect(half.share(within: 52..<104) == 0)
        #expect(IndexCoverage().share(within: 0..<104) == 1)
        #expect(IndexCoverage.whole.share(within: 0..<104) == 1)
    }

    @Test func aProfileReadWhileIndexingSaysHowMuchOfEachWindowItSaw() throws {
        var early = ProfileEvidence(head: Fixture.head)
        for day in 0..<20 { early.add(["pets.dog"], daysAgo: day, country: "Georgia") }
        let few = early.entries(for: [.dog, .newPet, .travelsAbroad], coverage: .partial(20))
        #expect(few.map(\.value) == [.unknown(.stillIndexing), .unknown(.stillIndexing), .unknown(.stillIndexing)])
        #expect(abs(few[0].coverage - 20.0 / 728) < 1e-9)
        #expect(abs(few[2].coverage - 20.0 / 1092) < 1e-9)
        #expect(early.answer(.dog) == .unknown(.tooFewPhotos))

        for day in 20..<90 { early.add(["pets.dog"], daysAgo: day) }
        let rough = early.entries(for: [.dog, .houseplants], coverage: .partial(90))
        #expect(try #require(probability(rough[0].value)) > 0.95)
        #expect(rough[1].value == .unknown(.noEvidence))
        #expect(abs(rough[0].coverage - 90.0 / 728) < 1e-9)
        #expect(early.photos == 90 && early.dayCount == 90)
        early.add(daysAgo: 60, country: "Japan")
        early.add(daysAgo: 80, country: "Japan")
        #expect(early.answer(.travelsAbroad, coverage: .partial(90)) == .probability(0.95))
    }
}
