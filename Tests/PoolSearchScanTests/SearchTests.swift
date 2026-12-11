import Foundation
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolModelsTesting
import PoolSearch
@_spi(PoolCLI) @testable import PoolSearchScan
@_spi(PoolCLI) import PoolSearchTesting
import PoolSources
import Testing

private func record(_ id: String) -> PhotoRecord {
    let date = Date(timeIntervalSince1970: 1_000)
    return PhotoRecord(
        id: id, source: "a", contentSignature: "1", creationDate: date, modificationDate: date, location: nil,
        kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 10, pixelHeight: 10, duration: .zero,
    )
}

private func match(_ id: String, _ score: Double) -> Match { Match(photo: record(id), score: score, area: nil, moment: nil) }

@Suite struct SearchTests {
    private func search(_ index: InMemorySearchIndex<ModelError>, isIndexing: Bool = false) -> Search<ModelError> {
        Search(
            index: index, people: FixedPeopleLookup([:]) { .unknown($0) }, model: .siglip2,
            backend: FixedEmbedder(imageVector: [1, 0], textVectors: ["a dog": [1, 0]]), isIndexing: { isIndexing })
    }

    private func query(_ text: String) -> PhotoQuery {
        var query = PhotoQuery()
        query.texts = [text]
        query.limit = 10
        return query
    }

    @Test func photosRankByHowCloseTheirVectorIsToTheText() async throws {
        let index = InMemorySearchIndex<ModelError>(
            photos: [record("far"), record("near"), record("middle")],
            vectors: ["far": [0, 1], "near": [1, 0], "middle": [0.7, 0.7]])
        let results = try await search(index).results(for: query("a dog"))
        #expect(results.matches.map(\.photo.id) == ["near", "middle", "far"])
        #expect(results.totalCount == 3)
    }

    private func search(_ index: InMemorySearchIndex<ModelError>, texts: [String: [Float]]) -> Search<ModelError> {
        Search(
            index: index, people: FixedPeopleLookup([:]) { .unknown($0) }, model: .siglip2,
            backend: FixedEmbedder(imageVector: [1, 0], textVectors: texts), isIndexing: { false })
    }

    @Test func eachMatchCarriesItsScoreToEachTextInTheirOrder() async throws {
        let index = InMemorySearchIndex<ModelError>(photos: [record("dog"), record("cat")], vectors: ["dog": [1, 0], "cat": [0, 1]])
        var query = query("a dog")
        query.texts = ["a dog", "a cat"]
        let results = try await search(index, texts: ["a dog": [1, 0], "a cat": [0, 1]]).results(for: query)
        let scores = Dictionary(uniqueKeysWithValues: results.matches.map { ($0.photo.id, $0.textScores) })
        #expect(scores["dog"]!.map { ($0 * 100).rounded() } == [100, 0])
        #expect(scores["cat"]!.map { ($0 * 100).rounded() } == [0, 100])
        // Averaged, both are halfway; neither text alone would say which matched.
        #expect(results.matches.allSatisfy { abs(($0.score ?? 0) - 0.7071) < 0.001 })
    }

    @Test func withAnyTextAPhotoScoresItsClosestTextAndTheFloorAsksForOneOfThem() async throws {
        let index = InMemorySearchIndex<ModelError>(
            photos: [record("dog"), record("cat"), record("car")],
            vectors: ["dog": [1, 0, 0], "cat": [0, 1, 0], "car": [0, 0, 1]])
        var query = query("a dog")
        query.texts = ["a dog", "a cat"]
        query.textMatch = .any
        query.minimumScore = 0.9
        let results = try await search(index, texts: ["a dog": [1, 0, 0], "a cat": [0, 1, 0]]).results(for: query)
        #expect(Set(results.matches.map(\.photo.id)) == ["dog", "cat"])
        #expect(results.matches.allSatisfy { abs(($0.score ?? 0) - 1) < 0.001 })
        // Averaged, no photo comes within 0.9 of the texts' middle.
        query.textMatch = .average
        #expect(try await search(index, texts: ["a dog": [1, 0, 0], "a cat": [0, 1, 0]]).results(for: query).matches.isEmpty)
    }

    @Test func aVideoScoresEachTextByItsClosestFrame() async throws {
        let index = InMemorySearchIndex<ModelError>(
            photos: [record("clip")], vectors: ["clip": [0, 0, 1]],
            frames: [(id: "clip", time: 1, vector: [1, 0, 0]), (id: "clip", time: 2, vector: [0, 1, 0])])
        var query = query("a dog")
        query.texts = ["a dog", "a cat"]
        query.textMatch = .any
        let match = try #require(try await search(index, texts: ["a dog": [1, 0, 0], "a cat": [0, 1, 0]]).results(for: query).matches.first)
        #expect(match.textScores.map { ($0 * 100).rounded() } == [100, 100])
        #expect(match.moment == .seconds(1))

        // With one text the frame that wins gives both the score and the text's score.
        let single = try #require(try await search(index, texts: ["a cat": [0, 1, 0]]).results(for: self.query("a cat")).matches.first)
        #expect(single.textScores.map { ($0 * 100).rounded() } == [100])
        #expect(single.score.map { ($0 * 100).rounded() } == 100)
    }

    @Test func aSearchBeforeAnyVectorIsRefusedAsNeverIndexedUnlessAnIndexerIsAtWork() async {
        let index = InMemorySearchIndex<ModelError>(photos: [record("a"), record("b")])
        await #expect {
            try await search(index).results(for: query("a dog"))
        } throws: { error in
            guard case SearchError<ModelError>.notIndexed(model: "siglip2") = error else { return false }
            return true
        }
        await #expect {
            try await search(index, isIndexing: true).results(for: query("a dog"))
        } throws: { error in
            guard case SearchError<ModelError>.indexing(let progress) = error else { return false }
            return progress == IndexProgress(total: 2, embedded: 0, failed: 0, located: 0)
        }
    }

    @Test func aPlainTextSearchRanksByWordsOnlyOnceTheIndexHoldsReadText() async throws {
        var index = InMemorySearchIndex<ModelError>(
            photos: [record("near"), record("menu"), record("invoice")],
            vectors: ["near": [1, 0], "menu": [0.9, 0.436], "invoice": [0.7, 0.7]])
        #expect(try !search(index).rankedByWordsWhenRead(query("a dog")).hybrid)
        index.words = ["menu": "lunch menu", "invoice": "a dog on an invoice"]
        let plain = try search(index).rankedByWordsWhenRead(query("a dog"))
        #expect(plain.hybrid)
        #expect(try await search(index).results(for: plain).matches.map(\.photo.id) == ["near", "invoice", "menu"])
        #expect(try await search(index).results(for: query("a dog")).matches.map(\.photo.id) == ["near", "menu", "invoice"])
        // Nothing to rank by words: no search text, or a date order.
        var listing = PhotoQuery()
        listing.kinds = [.photo]
        #expect(try !search(index).rankedByWordsWhenRead(listing).hybrid)
        var newest = query("a dog")
        newest.sort = .newest
        #expect(try !search(index).rankedByWordsWhenRead(newest).hybrid)
    }

    @Test func eachMatchSaysWhyItMatchedFromFactsTheIndexHolds() async throws {
        var invoice = record("invoice")
        invoice.place = "Lisbon, Portugal"
        let index = InMemorySearchIndex<ModelError>(
            photos: [record("near"), invoice], vectors: ["near": [1, 0], "invoice": [0.7, 0.7]],
            words: ["invoice": "Invoice 204 for a dog"], categories: ["invoice": "Receipt"])
        let plain = try await search(index).results(for: query("a dog"))
        #expect(Dictionary(uniqueKeysWithValues: plain.matches.map { ($0.photo.id, $0.reasons) }) == ["near": [], "invoice": [.words(["a", "dog"])]])

        var asked = query("a dog")
        asked.hybrid = true
        asked.words = ["invoice 204"]
        asked.places = ["Lisbon"]
        asked.categories = ["receipt"]
        (asked.from, asked.to) = (Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 2_000))
        let results = try await search(index).results(for: asked)
        let reasons = Dictionary(uniqueKeysWithValues: results.matches.map { ($0.photo.id, $0.reasons) })
        let dates = Match.Reason.dates(from: asked.from, to: asked.to)
        #expect(reasons["invoice"] == [.words(["invoice", "204", "a", "dog"]), .place("Lisbon, Portugal"), dates, .category("Receipt")])
        // The fake applies no filter: a photo without the facts says only what the query itself fixes.
        #expect(reasons["near"] == [.words(["invoice", "204"]), dates])
    }

    @Test func aPhotoSaysTheWordsItsTextHoldsWhateverRankedItAndAnOutlineMatchNamesTheOutline() async throws {
        var inside = record("inside")
        inside.location = Coordinate(latitude: 40.99, longitude: 29.03)
        inside.place = "Istanbul, Türkiye"
        let index = InMemorySearchIndex<ModelError>(
            photos: [record("menu"), inside, record("ticket")],
            vectors: ["menu": [1, 0], "inside": [0.9, 0.436], "ticket": [0.7, 0.7]],
            words: ["menu": "dog food", "ticket": "a dog ticket"])
        var asked = query("a dog")
        let byImage = Dictionary(uniqueKeysWithValues: try await search(index).results(for: asked).matches.map { ($0.photo.id, $0.reasons) })
        #expect(byImage["menu"] == [.words(["dog"])])
        #expect(byImage["ticket"] == [.words(["a", "dog"])])
        asked.hybrid = true
        let byWordsToo = Dictionary(uniqueKeysWithValues: try await search(index).results(for: asked).matches.map { ($0.photo.id, $0.reasons) })
        #expect(byWordsToo == byImage)

        var outlined = query("a dog")
        outlined.resolution.placeAreas = [Area(name: "Kadıköy", shape: .circle(center: Coordinate(latitude: 40.99, longitude: 29.03), radius: 1_000))]
        let found = try await search(index).results(for: outlined).matches
        #expect(found.map(\.photo.id) == ["inside"])
        #expect(found.first?.reasons == [.place("Kadıköy")])
    }

    @Test func whatTheModelThrowsComesBackWrapped() async {
        let index = InMemorySearchIndex<ModelError>(photos: [record("a")], vectors: ["a": [1, 0]])
        await #expect {
            try await search(index).results(for: query("a cat"))
        } throws: { error in
            guard case SearchError<ModelError>.failed(.loadFailed) = error else { return false }
            return true
        }
    }

    @Test func fusionLiftsAPhotoBothRankingsLikeAndAdmitsOneOnlyItsWordsFind() {
        let byVector = [match("a", 0.9), match("b", 0.8), match("c", 0.7)]
        let found = ["d": match("d", 0.1), "c": match("c", 0.7)]
        let fused = Search<Never>.fused(byVector, foundByWords: found, textRanks: ["c": 1, "d": 2], withWords: ["a", "b", "c", "d"])
        #expect(fused.map(\.photo.id) == ["c", "d", "a", "b"])
    }

    @Test func aPhotoWithoutWordsKeepsItsPlaceUnderFusion() {
        let byVector = [match("a", 0.9), match("b", 0.8), match("c", 0.7), match("d", 0.6)]
        let fused = Search<Never>.fused(byVector, foundByWords: [:], textRanks: ["d": 1], withWords: ["b", "d"])
        #expect(fused.map(\.photo.id) == ["a", "d", "c", "b"])
    }

    @Test func eachPhotoWithWordsCarriesTheFusionThatOrderedIt() {
        let byVector = [match("a", 0.9), match("b", 0.8), match("c", 0.7), match("d", 0.6)]
        let fused = Search<Never>.fused(byVector, foundByWords: [:], textRanks: ["d": 1], withWords: ["b", "d"])
        // The scores are out of order, as an agent saw them: the fusion values say why.
        #expect(fused.map(\.score) == [0.9, 0.6, 0.7, 0.8])
        #expect(fused.map { $0.fusion == nil } == [true, false, true, false])
        let wordy = fused.compactMap(\.fusion)
        #expect(wordy == wordy.sorted(by: >) && wordy[0] > wordy[1])
    }

    @Test func aPhotoFoundOnlyByItsWordsJoinsThePoolAndMovesNoOneInsideIt() {
        // "a" and "b" are the pool and have no words; "z" lies beyond it and its words find it.
        let fused = Search<Never>.fused([match("a", 0.9), match("b", 0.8)], foundByWords: ["z": match("z", 0.1)], textRanks: ["z": 1], withWords: ["z"])
        #expect(fused.map(\.photo.id) == ["a", "b", "z"])
    }
}

/// The likely-first scoring and the scan use `Search.dots`: widening with vImage and dotting with vDSP gives the scores,
/// and so the order, of a plain loop over the same half floats.
@Suite struct HalfFloatDotTests {
    @Test func acceleratedDotsMatchAPlainLoopAndKeepItsOrder() {
        // Fixed vectors: a seeded generator, so the order compared is the same every run.
        var generator = SplitMix(seed: 7)
        func unit(_ count: Int) -> [Float] {
            let raw = (0..<count).map { _ in Float.random(in: -1...1, using: &generator) }
            let norm = sqrt(raw.reduce(0) { $0 + $1 * $1 })
            return raw.map { $0 / norm }
        }
        let dimension = 768
        let queries = (0..<6).map { _ in unit(dimension) }
        let vectors = (0..<200).map { _ in unit(dimension).map(Float16.init) }
        var accelerated = [Double](), plain = [Double]()
        for vector in vectors {
            vector.withUnsafeBufferPointer { halves in
                accelerated.append(Search<Never>.dots(queries, halves).max() ?? 0)
                plain.append(queries.map { query in zip(query, halves).reduce(0.0) { $0 + Double($1.0) * Double(Float($1.1)) } }.max() ?? 0)
            }
        }
        for (a, b) in zip(accelerated, plain) { #expect(abs(a - b) < 1e-4) }
        let order = { (scores: [Double]) in scores.indices.sorted { scores[$0] > scores[$1] } }
        #expect(order(accelerated) == order(plain))
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct TopKTests {
    @Test func keepsTheBestInOrderWithinCapacity() {
        var top = TopK<Int>(capacity: 3, by: >)
        for value in [5, 1, 9, 7, 3, 9, 2] { top.insert(value) }
        #expect(top.sorted == [9, 9, 7])
    }
}
