@_spi(PoolCLI) import PoolPlaces
@_spi(PoolCLI) import PoolPlacesTesting
import PoolSources
import Testing

@Suite struct PlacesTests {
    @Test func namesCompareWithoutCaseAccentsOrDotlessI() {
        #expect(Places.key("Kadıköy") == "kadikoy")
        #expect(Places.key("  São   Paulo ") == "sao paulo")
        #expect(Places.key("ТБИЛИСИ") == Places.key("Тбилиси"))
    }

    @Test func aCountryGoesByItsCodeAndItsNameInOtherLanguages() {
        #expect(Places.isCountryCode("ge") && Places.isCountryCode("TR"))
        #expect(!Places.isCountryCode("Georgia"))
        let names = Places.countryNames("GE").map(Places.key)
        #expect(names.contains("georgia") && names.contains("грузия"))
    }

    @Test func theFixedLookupGivesTheNearestPlaceWithinItsReach() {
        let tbilisi = Places.Place(
            id: 1, name: "Tbilisi", names: ["Tbilisi"], region: nil, countryCode: "GE", country: "Georgia",
            population: 1_049_498, coordinate: Coordinate(latitude: 41.6941, longitude: 44.8337),
        )
        let lookup: any PlaceLookup & CountryLookup = FixedPlaceLookup([tbilisi])
        #expect(lookup.place(for: Coordinate(latitude: 41.7, longitude: 44.8))?.label == "Tbilisi, Georgia")
        #expect(lookup.place(for: Coordinate(latitude: 43, longitude: 44.8)) == nil)
        #expect(lookup.isCountry("georgia") && lookup.isCountry("GE") && !lookup.isCountry("Tbilisi"))
    }
}
