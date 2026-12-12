import Foundation
@testable import PoolProfile
import Testing

struct ProfileReviewTests {
    private let draft = ProfileDraft(catalogVersion: "2026.1", entries: [
        .init(trait: .dog, answer: .probability(0.913), examples: ["photo-1", "photo-2"]),
        .init(trait: .coffee, answer: .probability(0.999), examples: ["photo-3"]),
        .init(trait: .travelStyle, answer: .choice(["mountains": 0.56, "beach": 0.26, "city": 0.14, "none": 0.04]), examples: []),
        .init(trait: .activities, answer: .selection(["cycling": 0.81, "climbing": 0.62]), examples: ["photo-4"]),
        .init(trait: .timeInNature, answer: .level("often"), examples: []),
        .init(trait: .liveMusic, answer: .unknown(.tooFewPhotos), examples: []),
    ])

    private func json(_ profile: SharedProfile) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(profile), as: UTF8.self)
    }

    private func shared(_ trait: ProfileTrait, _ answer: ProfileAnswer) -> ProfileAnswer? {
        ProfileReview(ProfileDraft(catalogVersion: "2026.1", entries: [.init(trait: trait, answer: answer, examples: [])])).approved().answers[trait.id]?.value
    }

    private func decoded(_ answers: String, approved: String = "true") throws -> SharedProfile {
        try JSONDecoder().decode(SharedProfile.self, from: Data(#"{"catalog":"2026.1","approvedByPerson":\#(approved),"answers":{\#(answers)}}"#.utf8))
    }

    @Test func anApprovedProfileRoundsWhatWasInferred() throws {
        let shared = ProfileReview(draft).approved()
        #expect(shared.catalogVersion == "2026.1")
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
        review.setShared(false, for: .dog)
        #expect(review.approved().answers["pets.dog"] == nil)
        review.setShared(true, for: .dog)
        #expect(review.approved().answers["pets.dog"] != nil)
    }

    @Test func whatThePersonStatesReplacesWhatWasInferred() throws {
        var review = ProfileReview(draft)
        review.state(.yesNo(false), for: .dog)
        review.state(.option("beach"), for: .travelStyle)
        review.state(.options(["running"]), for: .activities)
        review.state(.option("mostly"), for: .timeInNature)
        review.state(.yesNo(true), for: .liveMusic)
        let shared = review.approved()
        #expect(shared.answers["pets.dog"] == .init(.probability(0), statedByPerson: true))
        #expect(shared.answers["travel.style"]?.value == .choice(["mountains": 0, "beach": 1, "city": 0, "snow": 0, "countryside": 0, "none": 0]))
        #expect(shared.answers["fitness.activities"]?.value == .selection(["running": 1]))
        #expect(shared.answers["lifestyle.nature"]?.value == .level("mostly"))
        #expect(shared.answers["hobbies.live_music"]?.value == .probability(1))
        #expect(shared.answers["food.coffee"]?.statedByPerson == false)
        #expect(try json(shared).contains(#""pets.dog":{"likelihood":"veryUnlikely","probability":0,"statedByPerson":true}"#))
        #expect(try JSONDecoder().decode(SharedProfile.self, from: Data(try json(shared).utf8)) == shared)

        review.state(nil, for: .dog)
        #expect(review.approved().answers["pets.dog"]?.value == .probability(0.9))
        review.state(.noneOfTheOptions, for: .travelStyle)
        #expect(review.approved().answers["travel.style"]?.value == .choice(["mountains": 0, "beach": 0, "city": 0, "snow": 0, "countryside": 0, "none": 1]))
    }

    @Test(arguments: [
        (ProfileStatement.option("beach"), ProfileTrait.dog), (.yesNo(true), .travelStyle), (.option("moon"), .travelStyle),
        (.options(["running", "chess"]), .activities), (.noneOfTheOptions, .timeInNature), (.yesNo(true), .cat),
    ])
    func aStatementThatDoesNotFitOrNamesATraitNotAskedChangesNothing(statement: ProfileStatement, trait: ProfileTrait) {
        var review = ProfileReview(draft)
        let changed = review.state(statement, for: trait)
        #expect(!changed)
        #expect(review == ProfileReview(draft))
        let shared = review.setShared(false, for: .cat)
        #expect(!shared)
    }

    @Test func anInferredAnswerIsSharedOnlyInTheShapeItsTraitHolds() {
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
        let twice = ProfileDraft(catalogVersion: "2026.1", entries: [
            .init(trait: .dog, answer: .probability(0.9), examples: []), .init(trait: .dog, answer: .probability(0.1), examples: []),
        ])
        #expect(ProfileReview(twice).approved().answers == ["pets.dog": .init(.probability(0.9), statedByPerson: false)])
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
        #expect(try decoded(#""pets.dog":{"probability":0.5}"#).answers["pets.dog"]?.value == .probability(0.5))
        #expect(throws: DecodingError.self) { try decoded(#""pets.dog":{"probability":0.5}"#, approved: "false") }
    }
}
