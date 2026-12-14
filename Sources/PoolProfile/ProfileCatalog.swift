/// The fixed list of traits a profile may hold, under a version. A trait or an option read by a scorer is in the list
/// only once that scorer has been measured against search on public photos and clearly beats it.
///
/// The list is the whole of what can be read. Health, religion, politics, sexual orientation, income, age,
/// children, pregnancy, relationships, occupation, home and places, routine, who the person is with, appearance,
/// drinking, gambling, dietary restrictions and purchases have no trait, so no request for a profile reaches them and no
/// consent unlocks them. That limits `PhotoIndex.profile(_:)` only: `fit(of:)` takes any item an app writes. No trait reads faces, other people, a place finer than the country, or the text in a photo.
public struct ProfileCatalog: Sendable, Hashable {
    /// What a `SharedProfile` carries, so its reader knows which list the values come from. It changes whenever
    /// a trait is added, removed or changes its meaning or options.
    public let version: String
    /// Every trait, in the order a screen lists them.
    public let traits: [ProfileTrait]

    /// The trait named `id`, or nil when the catalog has none.
    public func trait(_ id: String) -> ProfileTrait? {
        traits.first { $0.id == id }
    }

    /// The catalog this build reads.
    public static let current = ProfileCatalog(version: "2026.1", traits: [
        .dog, .cat, .newPet,
        .coffee, .homeCooking, .cuisines,
        // `.travelsAbroad` goes back here once the standard setup installs place names: without them it only reads `needsLocation`.
        .travelStyle,
        .hiking, .activities,
        .liveMusic, .cultureOutings,
        .houseplants, .timeInNature,
    ])
}

extension ProfileTrait {
    /// `pets.dog`: a dog shows in the person's own photos across many days and months.
    public static let dog = ProfileTrait("pets.dog", .yesNo, "Has a dog")
    /// `pets.cat`: a cat shows in the person's own photos across many days and months.
    public static let cat = ProfileTrait("pets.cat", .yesNo, "Has a cat")
    /// `pets.new`: a dog or a cat began to show in the last six months and did not in the year before.
    public static let newPet = ProfileTrait("pets.new", .yesNo, "Got a pet in the last 6 months")
    /// `food.coffee`: coffee drinks and cafés are photographed often.
    public static let coffee = ProfileTrait("food.coffee", .yesNo, "Into coffee")
    /// `food.home_cooking`: cooking and meals made at home are photographed often.
    public static let homeCooking = ProfileTrait("food.home_cooking", .yesNo, "Cooks at home")
    /// `food.cuisines`: the kinds of dishes that show across meals out. Given only when at least two do.
    public static let cuisines = ProfileTrait("food.cuisines", .anyOf([
        .init("ramen_sushi", "Ramen and sushi"), .init("pasta_pizza", "Pasta and pizza"), .init("tacos", "Tacos"),
        .init("curry", "Curry"), .init("pho", "Pho and noodle soups"), .init("dim_sum", "Dim sum and dumplings"),
        .init("pastries", "Pastries and cakes"),
    ]), "Food they eat out")
    /// `travel.abroad`: the person's own photos come from more than one country in the last three years. An
    /// estimate from the weeks spent in each country, not a fact.
    public static let travelsAbroad = ProfileTrait("travel.abroad", .yesNo, "Travels abroad", needsLocation: true)
    /// `travel.style`: the landscape that leads the person's photos of places, at home or away.
    public static let travelStyle = ProfileTrait("travel.style", .oneOf([
        .init("beach", "Beach"), .init("city", "City"), .init("mountains", "Mountains and lakes"), .init("snow", "Snow"),
        .init("countryside", "Countryside"),
    ]), "Travel style")
    /// `fitness.hiking`: trails and hikes are photographed on many days.
    public static let hiking = ProfileTrait("fitness.hiking", .yesNo, "Hikes")
    /// `fitness.activities`: the sports that show, by their gear and settings, never by a body.
    public static let activities = ProfileTrait("fitness.activities", .anyOf([
        .init("running", "Running"), .init("cycling", "Cycling"), .init("swimming", "Swimming"),
        .init("racket", "Racket sports"), .init("team_ball", "Team ball sports"),
        .init("martial_arts", "Martial arts"), .init("snow", "Snow sports"),
        .init("surf_paddle", "Surfing and paddling"),
    ]), "Sports")
    /// `hobbies.live_music`: concerts, gigs and festivals are photographed.
    public static let liveMusic = ProfileTrait("hobbies.live_music", .yesNo, "Goes to live music")
    /// `hobbies.culture`: the cultural outings that show.
    public static let cultureOutings = ProfileTrait("hobbies.culture", .anyOf([
        .init("museums", "Museums and galleries"), .init("theatre", "Theatre and dance"),
        .init("landmarks", "Architecture and landmarks"),
    ]), "Cultural outings")
    /// `home.houseplants`: houseplants and their care are photographed.
    public static let houseplants = ProfileTrait("home.houseplants", .yesNo, "Keeps houseplants")
    /// `lifestyle.nature`: the share of days with photos that were spent in nature, over the last two years.
    public static let timeInNature = ProfileTrait("lifestyle.nature", .level([
        .init("rare", "Rarely"), .init("some", "Sometimes"), .init("often", "Often"), .init("mostly", "Most days"),
    ]), "Time in nature")
}
