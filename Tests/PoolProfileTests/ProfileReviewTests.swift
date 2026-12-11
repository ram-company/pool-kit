import Foundation
@testable import PoolProfile
import Testing

struct ProfileReviewTests {
    private let draft = ProfileDraft(catalogVersion: "2026.1", entries: [
        .init(trait: .dog, answer: .probability(0.913), examples: ["photo-1", "photo-2"]),
        .init(trait: .coffee, answer: .probability(0.999), examples: ["photo-3"]),
        .init(trait: .travelStyle, answer: .choice(["mountains": 0.56, "beach": 0.26, "city": 0.14, "snow": 0, "countryside": 0, "none": 0.04]), examples: []),
        .init(trait: .activities, answer: .selection(["cycling": 0.81, "climbing": 0.62]), examples: ["photo-4"]),
        .init(trait: .timeInNature, answer: .level("often"), examples: []),
        .init(trait: .liveMusic, answer: .unknown(.tooFewPhotos), examples: []),
    ])

    private func json(_ profile: SharedProfile) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(profile), as: UTF8.self)
    }

    @Test func anApprovedProfileRoundsWhatWasInferred() throws {
        let shared = ProfileReview(draft).approved()
        #expect(shared.catalog == "2026.1")
        #expect(shared.approvedByPerson)
        #expect(shared.answers["pets.dog"]?.value == .probability(0.9))
        #expect(shared.answers["food.coffee"]?.value == .probability(0.95))
        #expect(shared.answers["travel.style"]?.value == .choice(["mountains": 0.55, "beach": 0.25, "city": 0.15, "snow": 0, "countryside": 0, "none": 0.05]))
        #expect(shared.answers["fitness.activities"]?.value == .selection(["cycling": 0.8, "climbing": 0.6]))
        #expect(shared.answers["lifestyle.nature"]?.value == .level("often"))
        #expect(shared.answers["hobbies.live_music"]?.value == .unknown(.tooFewPhotos))
    }

    @Test func theJSONHoldsNoPhotoAndReadsBackTheSame() throws {
        let shared = ProfileReview(draft).approved()
        let text = try json(shared)
        #expect(!text.contains("photo-"))
        #expect(text.contains(#""pets.dog":{"likelihood":"veryLikely","probability":0.9}"#))
        #expect(text.contains(#""hobbies.live_music":{"unknown":"tooFewPhotos"}"#))
        #expect(text.contains(#""lifestyle.nature":{"level":"often"}"#))
        #expect(text.contains(#""approvedByPerson":true"#))
        let top = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(top.keys) == ["catalog", "approvedByPerson", "answers"])
        #expect(try JSONDecoder().decode(SharedProfile.self, from: Data(text.utf8)) == shared)
    }

    @Test func aDraftCannotBeEncoded() {
        #expect(!((draft as Any) is any Encodable))
        #expect(!((ProfileReview(draft) as Any) is any Encodable))
    }

    @Test func aTraitThePersonLeavesOutIsAbsent() {
        var review = ProfileReview(draft)
        review.share(.dog, false)
        #expect(review.approved().answers["pets.dog"] == nil)
        review.share(.dog, true)
        #expect(review.approved().answers["pets.dog"] != nil)
    }

    @Test func whatThePersonStatesReplacesWhatWasInferred() throws {
        var review = ProfileReview(draft)
        let changed1 = review.state(.yesNo(false), for: .dog)
        #expect(changed1)
        let changed2 = review.state(.option("beach"), for: .travelStyle)
        #expect(changed2)
        let changed3 = review.state(.options(["running"]), for: .activities)
        #expect(changed3)
        let changed4 = review.state(.option("mostly"), for: .timeInNature)
        #expect(changed4)
        let changed5 = review.state(.yesNo(true), for: .liveMusic)
        #expect(changed5)
        let shared = review.approved()
        #expect(shared.answers["pets.dog"] == .init(.probability(0), statedByPerson: true))
        #expect(shared.answers["travel.style"]?.value == .choice(["mountains": 0, "beach": 1, "city": 0, "snow": 0, "countryside": 0, "none": 0]))
        #expect(shared.answers["fitness.activities"]?.value == .selection(["running": 1]))
        #expect(shared.answers["lifestyle.nature"]?.value == .level("mostly"))
        #expect(shared.answers["hobbies.live_music"]?.value == .probability(1))
        #expect(shared.answers["food.coffee"]?.statedByPerson == false)
        #expect(try json(shared).contains(#""pets.dog":{"likelihood":"veryUnlikely","probability":0,"statedByPerson":true}"#))
        #expect(try JSONDecoder().decode(SharedProfile.self, from: Data(try json(shared).utf8)) == shared)

        let changed6 = review.state(nil, for: .dog)
        #expect(changed6)
        #expect(review.approved().answers["pets.dog"]?.value == .probability(0.9))
        let changed7 = review.state(.option(nil), for: .travelStyle)
        #expect(changed7)
        #expect(review.approved().answers["travel.style"]?.value == .choice(["mountains": 0, "beach": 0, "city": 0, "snow": 0, "countryside": 0, "none": 1]))
    }

    @Test func aStatementThatDoesNotFitTheTraitChangesNothing() {
        var review = ProfileReview(draft)
        let changed8 = review.state(.option("beach"), for: .dog)
        #expect(!changed8)
        let changed9 = review.state(.yesNo(true), for: .travelStyle)
        #expect(!changed9)
        let changed10 = review.state(.option("moon"), for: .travelStyle)
        #expect(!changed10)
        let changed11 = review.state(.options(["running", "chess"]), for: .activities)
        #expect(!changed11)
        let changed12 = review.state(.option(nil), for: .timeInNature)
        #expect(!changed12)
        #expect(review == ProfileReview(draft))
    }

    @Test(arguments: [
        ["a": 0.333, "b": 0.333, "c": 0.334], ["a": 0.02, "b": 0.02, "none": 0.96], ["a": 2.0, "b": 1.0, "none": 1.0],
        ["a": 0.025, "b": 0.975], ["a": 1.0, "b": 0, "none": 0],
    ])
    func roundedSharesAreTwentiethsThatAddUpToOne(choice: [String: Double]) {
        let shares = Rounding.shares(choice)
        #expect(Set(shares.keys) == Set(choice.keys))
        #expect(shares.values.allSatisfy { ($0 * 20).rounded() == $0 * 20 || abs(($0 * 20).rounded() - $0 * 20) < 1e-9 })
        #expect(abs(shares.values.reduce(0, +) - 1) < 1e-9)
    }

    @Test func likelihoodWordsFollowTheRoundedProbabilities() {
        #expect([0.05, 0.1, 0.15, 0.35, 0.4, 0.6, 0.65, 0.85, 0.9, 0.95].map(ProfileLikelihood.init) == [
            .veryUnlikely, .veryUnlikely, .unlikely, .unlikely, .uncertain, .uncertain, .likely, .likely, .veryLikely, .veryLikely,
        ])
    }
}
