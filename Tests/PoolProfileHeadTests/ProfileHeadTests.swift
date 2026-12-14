import Foundation
import PoolProfile
@_spi(PoolCLI) @testable import PoolProfileHead
import Testing

struct ProfileHeadTests {
    @Test func aHeadForAnotherCatalogOrWithoutASignalIsRefused() {
        #expect(throws: ProfileHeadError.self) { try ProfileHead(json: Fixture.json(catalog: "1999.1")) }
        #expect(throws: ProfileHeadError.self) { try ProfileHead(json: Fixture.json(signals: Array(Fixture.signals.dropLast()))) }
        #expect(throws: ProfileHeadError.self) { try ProfileHead(json: Data("{}".utf8)) }
        #expect(throws: ProfileHeadError.self) { try ProfileHead(json: Fixture.json(signals: Fixture.signals + ["pets.dog"])) }
        #expect(throws: ProfileHeadError.self) { try ProfileHead(json: Fixture.json(photos: 0)) }
        #expect(Fixture.head.revision == "profile1")
        #expect(Fixture.head.model == "siglip2")
    }

    @Test func theCatalogReadsOneSignalPerYesNoTraitAndOnePerOption() {
        #expect(Fixture.signals.contains("pets.dog"))
        #expect(Fixture.signals.contains("travel.style.beach"))
        #expect(Fixture.signals.contains("food.cuisines.tacos"))
        #expect(Fixture.signals.contains("lifestyle.nature"))
        #expect(!Fixture.signals.contains("pets.new"))
        #expect(!Fixture.signals.contains("travel.abroad"))
        #expect(Set(Fixture.signals).count == Fixture.signals.count)
    }

    @Test func aPhotoShowsOnlyTheSignalsItsVectorReaches() {
        var margins = [Float](repeating: 0, count: Fixture.signals.count)
        var vector = [Float16](repeating: 0, count: Fixture.signals.count)
        vector[0] = 1
        let scored = vector.withUnsafeBufferPointer { Fixture.head.score($0, into: &margins) }
        #expect(scored)
        #expect(margins[0] == 5)
        #expect(margins.dropFirst().allSatisfy { $0 == -5 })
        let other = [Float16](repeating: 1, count: 3).withUnsafeBufferPointer { Fixture.head.score($0, into: &margins) }
        #expect(!other)
    }

    @Test func theScorersThePackageShipsReadAndCoverTheWholeCatalog() throws {
        let head = try #require(ProfileHead.bundled)
        #expect(head.model == "siglip2")
        #expect(Set(head.signals.map(\.name)) == Set(ProfileRecipe.signals(of: .current)))
        #expect(head.signals.count == 31)
        // One photo is within what chance gives: a library of 13 photos a day fires on 18 days in 688 at the measured 1 in 500.
        #expect(head.signals.allSatisfy { $0.photos == 2 })
    }
}
