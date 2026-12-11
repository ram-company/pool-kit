import PoolProfile
import Testing

struct ProfileCatalogTests {
    private let catalog = ProfileCatalog.current

    @Test func theCatalogHasFifteenTraitsUnderDistinctIds() {
        #expect(catalog.version == "2026.1")
        #expect(catalog.traits.count == 15)
        #expect(Set(catalog.traits.map(\.id)).count == 15)
        for trait in catalog.traits {
            #expect(catalog.trait(trait.id) == trait)
            #expect(Set(trait.kind.options.map(\.id)).count == trait.kind.options.count)
            #expect(!trait.kind.options.contains { $0.id == ProfileAnswer.none })
        }
    }

    @Test func everyKindOfAnswerHasATrait() {
        #expect(catalog.traits.count { $0.kind == .yesNo } == 10)
        #expect(ProfileTrait.travelStyle.kind.options.count == 5)
        #expect(ProfileTrait.cuisines.kind.options.count == 10)
        #expect(ProfileTrait.activities.kind.options.count == 10)
        #expect(ProfileTrait.cultureOutings.kind.options.count == 5)
        #expect(ProfileTrait.timeInNature.kind.options.map(\.id) == ["rare", "some", "often", "mostly"])
        #expect(catalog.traits.filter(\.needsLocation) == [.travelsAbroad])
    }

    @Test(arguments: [
        "health", "religion", "politics", "orientation", "income", "age", "children", "kids", "pregnan", "relationship",
        "occupation", "job", "address", "routine", "appearance", "body", "drink", "alcohol", "gambl", "diet", "purchase",
    ])
    func noTraitOrOptionNamesASensitiveTopic(word: String) {
        for trait in catalog.traits {
            let names = [trait.id, trait.title] + trait.kind.options.flatMap { [$0.id, $0.title] }
            #expect(!names.contains { $0.lowercased().split { !$0.isLetter }.contains { $0.hasPrefix(word) } }, "\(trait.id)")
        }
        #expect(catalog.trait("\(word).any") == nil)
    }
}
