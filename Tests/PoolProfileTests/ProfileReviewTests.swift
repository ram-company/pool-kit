import Foundation
@testable import PoolProfile
import Testing

struct ProfileReviewTests {
    private let profile = PhotoProfile(entries: [
        .init(trait: .dog, value: .probability(0.913), examples: ["photo-1", "photo-2"]),
        .init(trait: .coffee, value: .probability(0.999), examples: ["photo-3"]),
        .init(trait: .travelStyle, value: .choice(["mountains": 0.56, "beach": 0.26, "city": 0.14, "none": 0.04]), examples: []),
        .init(trait: .activities, value: .selection(["cycling": 0.81, "swimming": 0.62]), examples: ["photo-4"]),
        .init(trait: .timeInNature, value: .level("often"), examples: []),
        .init(trait: .liveMusic, value: .unknown(.tooFewPhotos), examples: []),
    ])

    private func json(_ profile: SharedProfile) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(profile), as: UTF8.self)
    }

    private func shared(_ trait: ProfileTrait, _ value: ProfileValue) -> ProfileValue? {
        ProfileReview(PhotoProfile(entries: [.init(trait: trait, value: value)])).approved().values[trait.id]?.value
    }

    private func decoded(_ answers: String, approved: String = "true") throws -> SharedProfile {
        try JSONDecoder().decode(SharedProfile.self, from: Data(#"{"catalog":"2026.1","approvedByPerson":\#(approved),"facts":{},"inferred":{\#(answers)}}"#.utf8))
    }

    @Test func anApprovedProfileRoundsWhatThePhotosSaid() throws {
        let shared = ProfileReview(profile).approved()
        #expect(shared.catalogVersion == "2026.1")
        #expect(shared.values["pets.dog"]?.value == .probability(0.9))
        #expect(shared.values["food.coffee"]?.value == .probability(0.95))
        #expect(shared.values["travel.style"]?.value == .choice(["mountains": 0.55, "beach": 0.25, "city": 0.15, "snow": 0, "countryside": 0, "none": 0.05]))
        #expect(shared.values["fitness.activities"]?.value == .selection(["cycling": 0.8, "swimming": 0.6]))
        #expect(shared.values["lifestyle.nature"]?.value == .level("often"))
        #expect(shared.values["hobbies.live_music"]?.value == .unknown(.tooFewPhotos))
    }

    @Test func theJSONHoldsNoPhotoAndReadsBackTheSame() throws {
        let shared = ProfileReview(profile).approved()
        let text = try json(shared)
        #expect(!text.contains("photo-"))
        #expect(text.contains(#""pets.dog":{"likelihood":"veryLikely","probability":0.9}"#))
        #expect(text.contains(#""hobbies.live_music":{"unknown":"tooFewPhotos"}"#))
        #expect(text.contains(#""lifestyle.nature":{"level":"often"}"#))
        #expect(text.contains(#""approvedByPerson":true"#))
        let top = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(top.keys) == ["catalog", "approvedByPerson", "facts", "inferred"])
        #expect(try JSONDecoder().decode(SharedProfile.self, from: Data(text.utf8)) == shared)
    }

    @Test func aProfileCannotBeEncodedUntilApproved() {
        #expect(!((profile as Any) is any Encodable))
        #expect(!((ProfileReview(profile) as Any) is any Encodable))
    }

    @Test func aTraitThePersonLeavesOutIsAbsent() {
        var review = ProfileReview(profile)
        review.setShared(false, for: .dog)
        #expect(review.approved().values["pets.dog"] == nil)
        review.setShared(true, for: .dog)
        #expect(review.approved().values["pets.dog"] != nil)
    }

    @Test func whatThePersonStatesReplacesWhatThePhotosSaid() throws {
        var review = ProfileReview(profile)
        review.state(.yesNo(false), for: .dog)
        review.state(.option("beach"), for: .travelStyle)
        review.state(.options(["running"]), for: .activities)
        review.state(.option("mostly"), for: .timeInNature)
        review.state(.yesNo(true), for: .liveMusic)
        let shared = review.approved()
        #expect(shared.values["pets.dog"] == .init(.probability(0), statedByPerson: true))
        #expect(shared.values["travel.style"]?.value == .choice(["mountains": 0, "beach": 1, "city": 0, "snow": 0, "countryside": 0, "none": 0]))
        #expect(shared.values["fitness.activities"]?.value == .selection(["running": 1]))
        #expect(shared.values["lifestyle.nature"]?.value == .level("mostly"))
        #expect(shared.values["hobbies.live_music"]?.value == .probability(1))
        #expect(shared.values["food.coffee"]?.statedByPerson == false)
        #expect(try json(shared).contains(#""pets.dog":{"likelihood":"veryUnlikely","probability":0,"statedByPerson":true}"#))
        #expect(try JSONDecoder().decode(SharedProfile.self, from: Data(try json(shared).utf8)) == shared)

        review.state(nil, for: .dog)
        #expect(review.approved().values["pets.dog"]?.value == .probability(0.9))
        review.state(.noneOfTheOptions, for: .travelStyle)
        #expect(review.approved().values["travel.style"]?.value == .choice(["mountains": 0, "beach": 0, "city": 0, "snow": 0, "countryside": 0, "none": 1]))
    }

    @Test(arguments: [
        (ProfileStatement.option("beach"), ProfileTrait.dog), (.yesNo(true), .travelStyle), (.option("moon"), .travelStyle),
        (.options(["running", "chess"]), .activities), (.noneOfTheOptions, .timeInNature), (.yesNo(true), .cat),
    ])
    func aStatementThatDoesNotFitOrNamesATraitNotAskedChangesNothing(statement: ProfileStatement, trait: ProfileTrait) {
        var review = ProfileReview(profile)
        let changed = review.state(statement, for: trait)
        #expect(!changed)
        #expect(review == ProfileReview(profile))
        let shared = review.setShared(false, for: .cat)
        #expect(!shared)
    }

    @Test func aValueFromPhotosIsSharedOnlyInTheShapeItsTraitHolds() {
        #expect(shared(.dog, .probability(.nan)) == .unknown(.noEvidence))
        #expect(shared(.dog, .probability(.infinity)) == .probability(0.05))
        #expect(shared(.dog, .probability(-3)) == .probability(0.05))
        #expect(shared(.dog, .probability(7)) == .probability(0.95))
        #expect(shared(.dog, .choice(["beach": 1])) == .unknown(.noEvidence))
        #expect(shared(.travelStyle, .choice(["beach": .infinity, "city": 0.5, "photo-9": 3])) == .choice(["beach": 0, "city": 1, "mountains": 0, "snow": 0, "countryside": 0, "none": 0]))
        #expect(shared(.travelStyle, .choice(["beach": 0, "city": -1])) == .unknown(.noEvidence))
        #expect(shared(.travelStyle, .choice([:])) == .unknown(.noEvidence))
        #expect(shared(.activities, .selection(["cycling": 0.8, "photo-9": 0.9, "running": .nan])) == .selection(["cycling": 0.8, "running": 0.05]))
        #expect(shared(.timeInNature, .level("photo-9")) == .unknown(.noEvidence))
    }

    @Test func aTraitGivenTwiceKeepsItsFirstEntry() {
        let twice = PhotoProfile(entries: [
            .init(trait: .dog, value: .probability(0.9), examples: []), .init(trait: .dog, value: .probability(0.1), examples: []),
        ])
        #expect(ProfileReview(twice).approved().values == ["pets.dog": .init(.probability(0.9), statedByPerson: false)])
    }

    @Test(arguments: [
        ["beach": 0.333, "city": 0.333, "mountains": 0.334], ["beach": 0.02, "city": 0.02, "none": 0.96], ["beach": 1.0, "city": 0.5, "none": 0.5],
        ["beach": 0.025, "none": 0.975], ["beach": 1.0],
    ])
    func aSharedChoiceIsInTwentiethsThatAddUpToOne(choice: [String: Double]) throws {
        guard case .choice(let shares) = shared(.travelStyle, .choice(choice)) else { Issue.record("not a choice"); return }
        #expect(shares.count == 6)
        #expect(shares.values.allSatisfy { (0...1).contains($0) && abs(($0 * 20).rounded() - $0 * 20) < 1e-9 })
        #expect(abs(shares.values.reduce(0, +) - 1) < 1e-9)
    }

    /// The card shows what leaves: near a word's bound the value from the photos would read one word and share another.
    @Test(arguments: [0.88, 0.63, 0.37, 0.12]) func aReviewItemShowsTheValueAsItIsShared(probability: Double) throws {
        let review = ProfileReview(PhotoProfile(entries: [.init(trait: .dog, value: .probability(probability))]))
        let item = try #require(review.items.first)
        let shared = try #require(review.approved().values[ProfileTrait.dog.id]?.value)
        #expect(item.value == shared)
        #expect(item.label == shared.label(for: .dog))
    }

    @Test func likelihoodWordsFollowTheRoundedProbabilities() {
        #expect([0.05, 0.1, 0.15, 0.35, 0.4, 0.6, 0.65, 0.85, 0.9, 0.95].map(ProfileLikelihood.init) == [
            .veryUnlikely, .veryUnlikely, .unlikely, .unlikely, .uncertain, .uncertain, .likely, .likely, .veryLikely, .veryLikely,
        ])
    }

    @Test(arguments: [
        #""pets.dog":{"probability":0.5,"unknown":"noEvidence"}"#, #""pets.dog":{}"#, #""pets.dog":{"probability":1.5}"#,
        #""pets.dog":{"probability":-0.1}"#, #""travel.style":{"choice":{"beach":2}}"#, #""fitness.activities":{"anyOf":{"running":-1}}"#,
        #""pets.dog":{"unknown":"because"}"#,
    ])
    func malformedAnswersAreRefused(answers: String) {
        #expect(throws: DecodingError.self) { try decoded(answers) }
    }

    @Test func aProfileThePersonDidNotApproveIsRefused() throws {
        #expect(try decoded(#""pets.dog":{"probability":0.5}"#).values["pets.dog"]?.value == .probability(0.5))
        #expect(throws: DecodingError.self) { try decoded(#""pets.dog":{"probability":0.5}"#, approved: "false") }
    }

    @Test func anEstimateFromCountriesIsNotAFact() throws {
        let profile = PhotoProfile(entries: [
            .init(trait: .dog, value: .probability(0.9)), .init(trait: .travelsAbroad, value: .probability(0.95)),
        ])
        #expect(profile.facts.isEmpty)
        #expect(profile.inferred.map(\.trait) == [.dog, .travelsAbroad])
        #expect(ProfileCatalog.current.traits.allSatisfy { $0.group == .inferred })
        let shared = ProfileReview(profile).approved()
        #expect(shared.facts.isEmpty)
        #expect(Set(shared.inferred.keys) == ["pets.dog", "travel.abroad"])
        #expect(try json(shared).contains(#""facts":{}"#))
    }

    @Test func coverageTravelsWithAValueRoundedDownAndIsLeftOutWhenWhole() throws {
        let shared = ProfileReview(PhotoProfile(entries: [
            .init(trait: .dog, value: .probability(0.9), coverage: 0.49), .init(trait: .cat, value: .probability(0.1)),
            .init(trait: .coffee, value: .probability(0.5), coverage: 7),
        ])).approved()
        #expect(shared.inferred["pets.dog"]?.coverage == 0.45)
        #expect(shared.inferred["food.coffee"]?.coverage == 1)
        let text = try json(shared)
        #expect(text.contains(#""pets.dog":{"coverage":0.45,"likelihood":"veryLikely","probability":0.9}"#))
        #expect(text.contains(#""pets.cat":{"likelihood":"veryUnlikely","probability":0.1}"#))
        #expect(try JSONDecoder().decode(SharedProfile.self, from: Data(text.utf8)) == shared)
        #expect(throws: DecodingError.self) { try decoded(#""pets.dog":{"probability":0.5,"coverage":1.5}"#) }
        let json = { (facts: String, inferred: String) in Data(#"{"catalog":"2026.1","approvedByPerson":true,"facts":{\#(facts)},"inferred":{\#(inferred)}}"#.utf8) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SharedProfile.self, from: json(#""pets.dog":{"probability":0.5}"#, "")) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SharedProfile.self, from: json(#""x.y":{"level":"a"}"#, #""x.y":{"level":"a"}"#)) }

        var review = ProfileReview(PhotoProfile(entries: [.init(trait: .dog, value: .unknown(.stillIndexing), coverage: 0.1)]))
        review.state(.yesNo(true), for: .dog)
        #expect(review.approved().inferred["pets.dog"]?.coverage == 1)
    }

    @Test func everyValueHasAShortLabelForACard() {
        let labels = PhotoProfile(entries: [
            .init(trait: .dog, value: .probability(0.93)), .init(trait: .cat, value: .probability(0.5)),
            .init(trait: .travelStyle, value: .choice(["mountains": 0.55, "beach": 0.25, "city": 0.15, "none": 0.05])),
            .init(trait: .activities, value: .selection(["cycling": 0.8, "swimming": 0.6, "running": 0.2])),
            .init(trait: .cuisines, value: .selection([:])), .init(trait: .timeInNature, value: .level("often")),
            .init(trait: .liveMusic, value: .unknown(.stillIndexing)), .init(trait: .hiking, value: .unknown(.noEvidence)),
        ]).entries.map(\.label)
        #expect(ProfileValue.choice(["beach": 0.3, "none": 0.7]).label(for: .travelStyle) == "None of these")
        #expect(ProfileValue.choice(["beach": 0.5, "none": 0.3, "city": 0.2]).label(for: .travelStyle) == "Beach, City")
        #expect(labels == ["Very likely", "Unsure", "Mountains and lakes, Beach", "Cycling, Swimming", "None stands out", "Often", "Still indexing", "Photos do not say"])
    }
}
