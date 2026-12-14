import PoolProfile
import Testing

struct ProfileCatalogTests {
    private let catalog = ProfileCatalog.current

    @Test func everyTraitHasItsOwnIdAndOptionsAndNothingElseCanBeAsked() {
        #expect(catalog.version == "2026.1")
        #expect(Set(catalog.traits.map(\.id)).count == catalog.traits.count)
        #expect(catalog.trait("health.any") == nil)
        for trait in catalog.traits {
            #expect(catalog.trait(trait.id) == trait)
            #expect(Set(trait.kind.options.map(\.id)).count == trait.kind.options.count)
            #expect(!trait.kind.options.contains { $0.id == ProfileValue.noneKey })
        }
    }

    @Test func everyKindOfValueHasATrait() {
        #expect(catalog.traits.contains { $0.kind == .yesNo })
        #expect(catalog.traits.contains { if case .oneOf = $0.kind { true } else { false } })
        #expect(catalog.traits.contains { if case .anyOf = $0.kind { true } else { false } })
        #expect(ProfileTrait.timeInNature.kind.options.map(\.id) == ["rare", "some", "often", "mostly"])
        #expect(catalog.traits.filter(\.needsLocation).isEmpty && ProfileTrait.travelsAbroad.needsLocation)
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
    }
}
