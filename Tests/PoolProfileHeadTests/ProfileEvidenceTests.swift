import Foundation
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
        #expect(try #require(probability(owner.value(.dog))) > 0.95)

        var visitor = ProfileEvidence.library()
        for photo in 0..<60 { visitor.add(["pets.dog"], daysAgo: 100, id: "cafe-\(photo)") }
        #expect(try #require(probability(visitor.value(.dog))) < 0.2)
    }

    @Test func aLibraryThatNeverShowsTheThingIsANoOnlyWhereAbsenceCounts() throws {
        let library = ProfileEvidence.library()
        #expect(try #require(probability(library.value(.dog))) < 0.1)
        #expect(try #require(probability(library.value(.coffee))) < 0.1)
        #expect(library.value(.houseplants) == .unknown(.noEvidence))
        #expect(library.value(.liveMusic) == .unknown(.noEvidence))
        #expect(library.value(.travelStyle) == .unknown(.noEvidence))
        #expect(library.value(.cuisines) == .unknown(.noEvidence))
        #expect(library.value(.activities) == .unknown(.noEvidence))
        #expect(library.value(.cultureOutings) == .unknown(.noEvidence))
    }

    @Test func tooFewDaysWithPhotosSayNothing() {
        var library = ProfileEvidence.library(days: 29)
        for day in 0..<29 { library.add(["pets.dog"], daysAgo: day * 3) }
        #expect(library.value(.dog) == .unknown(.tooFewPhotos))
        #expect(library.value(.timeInNature) == .unknown(.tooFewPhotos))
        #expect(library.value(.activities) == .unknown(.tooFewPhotos))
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
        #expect(library.value(.liveMusic) == .unknown(.noEvidence))
        for week in 0..<40 { library.add(["hobbies.live_music"], daysAgo: week * 14, id: "second-\(week)") }
        #expect(try #require(probability(library.value(.liveMusic))) > 0.95)
    }

    @Test func aDayCountsOnOneClearPhotoOrOnTwoCapturesAndABurstIsOneCapture() throws {
        func days(strong: Float? = 10, _ add: (inout ProfileEvidence) -> Void) throws -> Int {
            let head = try ProfileHead(json: Fixture.json(photos: 2, unit: "day", strong: strong))
            var library = ProfileEvidence(head: head)
            for day in 0..<60 { library.add(daysAgo: day) }
            add(&library)
            return library.reading(try #require(head.index(of: "pets.dog")), within: ProfileRecipe.recent).units
        }
        func dogs(at times: [Double]) -> (inout ProfileEvidence) -> Void {
            { library in for time in times { library.add(["pets.dog"], daysAgo: 3, id: "dog-\(time)", taken: time) } }
        }
        #expect(try days(dogs(at: [0])) == 0)
        #expect(try days { $0.add(["pets.dog"], daysAgo: 3, strength: 2) } == 1)
        #expect(try days(strong: nil) { $0.add(["pets.dog"], daysAgo: 3, strength: 2) } == 0)
        #expect(try days(dogs(at: [0, 0.5, 1, 1.5, 2])) == 0)
        #expect(try days(dogs(at: [0, 119])) == 0)
        #expect(try days(dogs(at: [0, 120])) == 1)
        #expect(try days(dogs(at: [300, 0, 1, 301])) == 1)
        // A scene taken every minute and a half is one capture however long it lasts.
        #expect(try days(dogs(at: [0, 90, 180, 270])) == 0)
        #expect(throws: ProfileHeadError.self) { try ProfileHead(json: Fixture.json(strong: -1)) }
    }

    @Test func aSignalCountsTheDaysOrTheWeeksThatShowIt() throws {
        func units(unit: String, photos: Int = 1, days: [Int]) throws -> Int {
            let head = try ProfileHead(json: Fixture.json(photos: photos, unit: unit))
            var library = ProfileEvidence(head: head)
            for day in 0..<600 { library.add(daysAgo: day) }
            for day in days { library.add(["pets.dog"], daysAgo: day, id: "dog-\(day)-\(library.photos)") }
            return library.reading(try #require(head.index(of: "pets.dog")), within: ProfileRecipe.recent).units
        }
        let visit = Array(100..<110)
        #expect(try units(unit: "day", days: visit) == 10)
        #expect(try units(unit: "week", days: visit) == 2)
        #expect(try units(unit: "week", photos: 2, days: [100, 101]) == 0)
        #expect(try units(unit: "week", photos: 2, days: [100, 100, 103]) == 1)
        #expect(try units(unit: "day", photos: 2, days: [100, 100, 103, 103, 104]) == 2)
    }

    @Test func oneDishAloneIsNotAnsweredAndTheThreeClearestAre() {
        var library = ProfileEvidence.library()
        for week in 0..<30 { library.add(["food.cuisines.tacos"], daysAgo: week * 14) }
        #expect(library.value(.cuisines) == .unknown(.noEvidence))
        for week in 0..<20 { library.add(["food.cuisines.curry"], daysAgo: week * 14 + 1) }
        guard case .selection(let two) = library.value(.cuisines) else { Issue.record("not a selection"); return }
        #expect(Set(two.keys) == ["tacos", "curry"])
        for (offset, dish) in ["pho", "pastries"].enumerated() {
            for week in 0..<(10 - offset * 3) { library.add(["food.cuisines.\(dish)"], daysAgo: week * 14 + 2 + offset) }
        }
        guard case .selection(let three) = library.value(.cuisines) else { Issue.record("not a selection"); return }
        #expect(Set(three.keys) == ["tacos", "curry", "pho"])
    }

    @Test func aChoiceSplitsByTheWeeksEachOptionShowsAndKeepsNone() throws {
        var library = ProfileEvidence.library()
        for week in 0..<30 { library.add(["travel.style.mountains"], daysAgo: week * 21) }
        for week in 0..<10 { library.add(["travel.style.beach"], daysAgo: week * 21 + 7) }
        guard case .choice(let choice) = library.value(.travelStyle) else { Issue.record("not a choice"); return }
        #expect(abs(choice.values.reduce(0, +) - 1) < 1e-9)
        #expect(try #require(choice["mountains"]) > 0.6)
        #expect(abs(try #require(choice["mountains"]) / (try #require(choice["beach"])) - 3) < 1e-6)
        #expect(try #require(choice[ProfileValue.noneKey]) < 0.1)
    }

    @Test(arguments: [(10, "rare"), (40, "some"), (100, "often"), (150, "mostly")])
    func timeInNatureIsTheShareOfDaysThatShowIt(days: Int, level: String) {
        var library = ProfileEvidence.library()
        for day in 0..<days { library.add(["lifestyle.nature"], daysAgo: day * 3) }
        #expect(library.value(.timeInNature) == .level(level))
    }

    @Test func aPetIsNewOnlyWhenTheYearBeforeDidNotShowOne() throws {
        var library = ProfileEvidence.library()
        for week in 0..<20 { library.add(["pets.cat"], daysAgo: week * 7) }
        #expect(try #require(probability(library.value(.newPet))) > 0.9)
        for week in 30..<60 { library.add(["pets.cat"], daysAgo: week * 7) }
        #expect(try #require(probability(library.value(.newPet))) < 0.1)
        for week in 0..<60 { library.add(["pets.dog"], daysAgo: week * 7 + 2) }
        #expect(library.value(.newPet) == .probability(0.05))
        #expect(ProfileEvidence.library(days: 60, every: 1).value(.newPet) == .unknown(.tooFewPhotos))

        var quietLately = ProfileEvidence(head: Fixture.head)
        for day in 0..<120 { quietLately.add(daysAgo: 200 + day * 3) }
        #expect(quietLately.value(.newPet) == .unknown(.tooFewPhotos))

        var secondPet = ProfileEvidence.library()
        for week in 0..<100 { secondPet.add(["pets.dog"], daysAgo: week * 7) }
        for week in 0..<20 { secondPet.add(["pets.cat"], daysAgo: week * 7 + 1) }
        #expect(try #require(probability(secondPet.value(.newPet))) > 0.9)
    }

    @Test func abroadReadsOnlyHowManyCountriesThereAre() {
        #expect(ProfileEvidence.library().value(.travelsAbroad) == .unknown(.needsLocation))
        var library = ProfileEvidence(head: Fixture.head)
        for day in 0..<60 { library.add(daysAgo: day * 3, country: "Georgia") }
        #expect(library.value(.travelsAbroad) == .probability(0.1))
        library.add(daysAgo: 400, country: "Japan")
        #expect(library.value(.travelsAbroad) == .probability(0.5))
        library.add(daysAgo: 420, country: "Japan")
        #expect(library.value(.travelsAbroad) == .probability(0.95))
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
        var failed = IndexCoverage.partial(364)
        failed.isComplete = true
        #expect(failed.share(within: 0..<104) == 0.5 && !failed.covers(0..<104))
        #expect(failed.isSettled(0..<104) && failed.isSettled(0..<52) && !half.isSettled(0..<104) && half.isSettled(0..<52))
    }

    @Test func everyEntryCarriesWhatWasCounted() throws {
        var library = ProfileEvidence.library(days: 100, every: 1)
        for day in [0, 1, 40, 99] { library.add(["pets.dog"], daysAgo: day) }
        library.add(["travel.style.mountains"], daysAgo: 5)
        library.add(["travel.style.beach"], daysAgo: 5)
        library.add(["travel.style.beach"], daysAgo: 70)
        let entries = library.entries(for: [.dog, .cat, .travelStyle, .newPet], coverage: .partial(100))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func day(_ month: Int, _ day: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: month, day: day))! }

        // 1 July, 30 June, 22 May and 24 March: four days in four months.
        #expect(entries[0].evidence == PhotoProfile.Evidence(days: 4, activeDays: 100, months: 4, first: day(3, 24), last: day(7, 1)))
        #expect(entries[1].value == .unknown(.stillIndexing))
        #expect(entries[1].evidence == PhotoProfile.Evidence(days: 0, activeDays: 100, months: 0))
        #expect(entries[2].evidence?.days == 2)
        #expect(entries[2].optionEvidence["beach"]?.days == 2 && entries[2].optionEvidence["mountains"]?.days == 1)
        #expect(entries[2].optionEvidence.count == ProfileTrait.travelStyle.kind.options.count)
        #expect(entries[3].evidence == nil && entries[0].optionEvidence.isEmpty)
    }

    @Test func anEarlyValueIsWorkedOutAsIfTheRestOfTheYearShowedNothing() throws {
        let head = try ProfileHead(json: Fixture.json(unit: "day"))
        // A week beside a dog at the top of a library of a photo a day.
        var visit = ProfileEvidence(head: head)
        for day in 0..<40 { visit.add(daysAgo: day) }
        for day in 0..<7 { visit.add(["pets.dog"], daysAgo: day) }
        let dog = try #require(head.index(of: "pets.dog"))
        #expect(visit.reading(dog, within: ProfileRecipe.recent).probability > 0.9)
        #expect(visit.value(.dog, coverage: .partial(40)) == .unknown(.stillIndexing))
        for day in 40..<364 { visit.add(daysAgo: day) }
        #expect(try #require(probability(visit.value(.dog, coverage: .partial(364)))) < 0.35)

        // A dog on every third day waits at forty days too, reads likely once a third of the year is read, and stays.
        var owner = ProfileEvidence(head: head)
        for day in 0..<40 { owner.add(day % 3 == 0 ? ["pets.dog"] : [], daysAgo: day) }
        #expect(owner.value(.dog, coverage: .partial(40)) == .unknown(.stillIndexing))
        for day in 40..<120 { owner.add(day % 3 == 0 ? ["pets.dog"] : [], daysAgo: day) }
        #expect(try #require(probability(owner.value(.dog, coverage: .partial(120)))) > 0.9)
        for day in 120..<364 { owner.add(day % 3 == 0 ? ["pets.dog"] : [], daysAgo: day) }
        #expect(try #require(probability(owner.value(.dog, coverage: .partial(364)))) > 0.9)
    }

    @Test func photosThatCouldNotBeEmbeddedAreNotReadAsShowingNothing() throws {
        var library = ProfileEvidence(head: Fixture.head)
        for day in 0..<200 { library.add(daysAgo: day) }
        var failed = IndexCoverage.partial(200)
        failed.isComplete = true
        let entries = library.entries(for: [.dog, .timeInNature], coverage: failed)
        #expect(entries.map(\.value) == [.unknown(.tooFewPhotos), .unknown(.tooFewPhotos)])
        #expect(entries.allSatisfy { $0.isSettled && $0.coverage < 1 })
        #expect(library.entries(for: [.dog], coverage: .partial(200)).map(\.isSettled) == [false])

        for day in 0..<60 { library.add(["pets.dog"], daysAgo: day * 3) }
        #expect(try #require(probability(library.value(.dog, coverage: failed))) > 0.95)
    }

    @Test func whatShowsIsSaidAtOnceAndWhatDoesNotShowWaitsForItsWindow() throws {
        var early = ProfileEvidence(head: Fixture.head)
        for day in 0..<20 { early.add(["pets.dog"], daysAgo: day, country: "Georgia") }
        let few = early.entries(for: [.dog, .newPet, .travelsAbroad], coverage: .partial(20))
        #expect(few.map(\.value) == [.unknown(.stillIndexing), .unknown(.stillIndexing), .unknown(.stillIndexing)])
        #expect(abs(few[0].coverage - 20.0 / 728) < 1e-9)
        #expect(abs(few[2].coverage - 20.0 / 1092) < 1e-9)
        #expect(early.value(.dog) == .unknown(.tooFewPhotos))

        for day in 20..<90 { early.add(["pets.dog"], daysAgo: day) }
        let rough = early.entries(for: [.dog, .cat, .houseplants, .activities, .timeInNature], coverage: .partial(90))
        #expect(try #require(probability(rough[0].value)) > 0.95)
        #expect(rough[0].examples.count == 6)
        #expect(rough.dropFirst().map(\.value) == [.unknown(.stillIndexing), .unknown(.stillIndexing), .unknown(.stillIndexing), .unknown(.stillIndexing)])
        #expect(abs(rough[0].coverage - 90.0 / 728) < 1e-9)
        #expect(early.photos == 90 && early.dayCount == 90)

        let halfAYear = early.entries(for: [.cat, .houseplants], coverage: .partial(200))
        #expect(halfAYear.map(\.value) == [.unknown(.stillIndexing), .unknown(.stillIndexing)])
        let covered = early.entries(for: [.cat, .houseplants, .activities], coverage: .partial(340))
        #expect(abs(covered[0].coverage - 340.0 / 728) < 1e-9)
        #expect(early.value(.travelsAbroad, coverage: .partial(340)) == .unknown(.stillIndexing))
        #expect(try #require(probability(covered[0].value)) < 0.1)
        #expect(covered.dropFirst().map(\.value) == [.unknown(.noEvidence), .unknown(.noEvidence)])

        early.add(daysAgo: 60, country: "Japan")
        early.add(daysAgo: 80, country: "Japan")
        #expect(early.value(.travelsAbroad, coverage: .partial(90)) == .probability(0.95))
    }

    @Test func aPetIsNotCalledNewWhileTheYearBeforeIsStillBeingRead() throws {
        var library = ProfileEvidence(head: Fixture.head)
        for day in 0..<280 { library.add(daysAgo: day) }
        for week in 0..<20 { library.add(["pets.dog"], daysAgo: week * 7) }
        #expect(library.value(.newPet, coverage: .partial(280)) == .unknown(.stillIndexing))
        #expect(try #require(probability(library.value(.newPet, coverage: .partial(78 * 7)))) > 0.9)
        #expect(IndexCoverage.partial(500, of: 546).covers(0..<78))
        #expect(!IndexCoverage.partial(480, of: 546).covers(0..<78))
    }

    @Test func aWindowTheListingHasNotReachedIsNotCovered() {
        var coverage = IndexCoverage.partial(364, of: 364)
        #expect(coverage.share(within: 0..<104) == 1)
        coverage.listedWeeks = 52
        #expect(coverage.share(within: 0..<52) == 1)
        #expect(coverage.share(within: 0..<104) == 0.5)
        #expect(coverage.covers(0..<52) && !coverage.covers(0..<104))
        #expect(coverage.share(within: 60..<104) == 0)
        coverage.listedWeeks = nil
        #expect(coverage.covers(0..<104))
    }

    @Test func photosAPassWasToldToStartWithDoNotMakeAnEarlyYes() throws {
        var album = ProfileEvidence(head: Fixture.head)
        var coverage = IndexCoverage()
        for day in 0..<700 { coverage.list(daysAgo: day) }
        for day in stride(from: 0, to: 700, by: 14) {
            album.add(["pets.dog"], daysAgo: day)
            coverage.index(daysAgo: day)
        }
        #expect(!coverage.isOneStretch)
        #expect(album.value(.dog, coverage: coverage) == .unknown(.stillIndexing))
        #expect(IndexCoverage.partial(90).isOneStretch && IndexCoverage.whole.isOneStretch && IndexCoverage().isOneStretch)
        coverage.isComplete = true
        #expect(try #require(probability(album.value(.dog, coverage: coverage))) > 0.95)
    }
}
