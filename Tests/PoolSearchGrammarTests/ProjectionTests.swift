import Foundation
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolSearchGrammar
@_spi(PoolCLI) import PoolSearchTesting
import PoolSources
import Testing

@Suite struct ProjectionTests {
    let interpreter = QueryInterpreter(vocabulary: DefaultVocabulary.value)
    let context = ContextSpec.fixtures.context

    @Test func nothingAcceptedSearchesTheTextByteForByte() {
        let text = "  Receipts from last spring in Tokyo!  "
        let query = interpreter.interpret(text, in: context).query(accepting: [])
        var literal = PhotoQuery()
        literal.texts = [text]
        #expect(query == literal)
    }

    @Test func unacceptedSpansStayWhereTheyWere() throws {
        let i = interpreter.interpret("receipts from last spring in Tokyo", in: context)
        let place = try #require(i.candidates.first { $0.payload == .place("Tokyo") })
        let date = try #require(i.candidates.first { if case .dates = $0.payload { true } else { false } })
        #expect(i.query(accepting: [date.id]).texts == ["receipts in Tokyo"])
        #expect(i.query(accepting: [place.id]).texts == ["receipts from last spring"])
        let both = i.query(accepting: i.certain)
        #expect(both.texts == ["receipts"])
        #expect(both.places == ["Tokyo"])
        #expect(both.from == context.calendar.date(from: DateComponents(year: 2026, month: 3, day: 1)))
        #expect(both.to == context.calendar.date(from: DateComponents(year: 2026, month: 6, day: 1)))
        #expect(String(i.text[place.range]) == "in Tokyo")
    }

    @Test func acceptedCandidatesCompileToTheQueryAHostWouldBuild() throws {
        let i = interpreter.interpret("my favorite photos of the beach with Anna no screenshots", in: context)
        var expected = PhotoQuery()
        expected.texts = ["beach"]
        expected.favoritesOnly = true
        expected.people = ["Anna"]
        expected.excludeScreenshots = true
        let q = i.query(accepting: i.certain)
        #expect(q.texts == expected.texts)
        #expect(q.people == expected.people)
        #expect(q.favoritesOnly == expected.favoritesOnly)
        #expect(q.excludeScreenshots == expected.excludeScreenshots)
        #expect(q.sort == expected.sort)
        #expect(q == expected)
        let videos = interpreter.interpret("videos from 2024", in: context).query(accepting: [1, 2])
        #expect(videos.kinds == [.video])
        #expect(videos.from == context.calendar.date(from: DateComponents(year: 2024, month: 1, day: 1)))
        #expect(videos.to == context.calendar.date(from: DateComponents(year: 2025, month: 1, day: 1)))
        #expect(videos.texts.isEmpty)
    }

    @Test func alternativesShareAGroupAndOnlyOneApplies() {
        let i = interpreter.interpret("pumpkins last fall", in: context)
        let readings = i.candidates.filter { if case .dates = $0.payload { true } else { false } }
        #expect(readings.count == 2)
        #expect(readings.allSatisfy { $0.confidence == .suggested && $0.group != nil && $0.group == readings[0].group })
        #expect(i.projection(accepting: Set(readings.map(\.id))).accepted.count == 1)
        #expect(i.certain.isEmpty)
    }

    @Test func utf16RangesSurviveEmojiAndCombiningMarks() throws {
        let text = "🎂 Cafe\u{301} with Anna 👩‍👩‍👧"
        let i = interpreter.interpret(text, in: context)
        let anna = try #require(i.candidates.first { $0.payload == .person("Anna") })
        let r = i.utf16Range(of: anna)
        #expect(r == 9..<18)
        #expect((text as NSString).substring(with: NSRange(location: r.lowerBound, length: r.count)) == "with Anna")
        #expect(i.query(accepting: [anna.id]).texts == ["🎂 Cafe\u{301} 👩‍👩‍👧"])
    }

    @Test func categoriesAreOnlySuggestedAndKeepTheirWord() throws {
        let i = interpreter.interpret("receipts", in: context)
        let c = try #require(i.candidates.first)
        #expect(c.payload == .category("receipt") && c.confidence == .suggested)
        let q = i.query(accepting: [c.id])
        #expect(q.texts == ["receipts"])
        #expect(q.categories == ["receipt"])
    }

    @Test func unsupportedNegationFiltersNothing() {
        let i = interpreter.interpret("concert videos not from 2022", in: context)
        let q = i.query(accepting: i.certain)
        #expect(q.from == nil && q.to == nil)
        #expect(q.kinds == [.video])
        #expect(q.texts == ["concert"])
        #expect(i.candidates.contains { $0.payload == .unsupported("not from 2022") })
    }

    @Test func anotherCalendarIsReadAsGregorianInItsZone() throws {
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        var islamic = Calendar(identifier: .islamicCivil)
        islamic.timeZone = tokyo
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = tokyo
        let i = interpreter.interpret("photos from 2024", in: InterpretationContext(now: context.now, calendar: islamic, hemisphere: .northern))
        let q = i.query(accepting: i.certain)
        #expect(q.from == gregorian.date(from: DateComponents(year: 2024, month: 1, day: 1)))
        #expect(q.to == gregorian.date(from: DateComponents(year: 2025, month: 1, day: 1)))
    }

    @Test func aNegatedTextCueOrPlaceListRequiresNothing() {
        let sign = interpreter.interpret("signs not with the text EXIT", in: context)
        #expect(!sign.candidates.contains { if case .textInPhoto = $0.payload { true } else { false } })
        #expect(sign.candidates.contains { $0.payload == .unsupported("not with the text EXIT") })
        // A date word in negated sign text may be the sign's own text: it filters nothing.
        let closed = interpreter.interpret("signs not saying CLOSED TODAY ONLY", in: context)
        #expect(closed.candidates.map(\.payload) == [.unsupported("not saying CLOSED TODAY ONLY")])
        let places = interpreter.interpret("dinner not in Tokyo or in Kyoto", in: context)
        #expect(!places.candidates.contains { if case .place = $0.payload { true } else { false } })
        #expect(places.query(accepting: places.certain).places.isEmpty)
    }

    @Test func aQuotedMediaWordStaysSearchText() throws {
        let i = interpreter.interpret("\"photo booth\" yesterday", in: context)
        let date = try #require(i.candidates.first { if case .dates = $0.payload { true } else { false } })
        #expect(i.query(accepting: [date.id]).texts == ["photo booth"])
        let inch = interpreter.interpret("12\" pizza photos from 2024", in: context)
        #expect(inch.query(accepting: inch.certain).texts == ["12 pizza"])
    }

    @Test func aWrittenDateKeepsItsYearAfterTheComma() throws {
        let i = interpreter.interpret("wedding on May 14, 2024", in: context)
        let date = try #require(i.candidates.first { if case .dates = $0.payload { true } else { false } })
        #expect(date.payload == .dates(from: context.calendar.date(from: DateComponents(year: 2024, month: 5, day: 14)), to: context.calendar.date(from: DateComponents(year: 2024, month: 5, day: 15))))
    }

    @Test func searchWordsNameNoPlaceOrPerson() {
        let vocabulary = QueryVocabulary(
            places: [.init(name: "A"), .init(name: "Sydney", aliases: ["on", "悉尼"])],
            people: [.init(id: "me"), .init(id: "p1", aliases: ["Anna", "with"])]).withoutSearchWords()
        #expect(vocabulary.places == [.init(name: "Sydney", aliases: ["悉尼"])])
        #expect(vocabulary.people == [.init(id: "p1", aliases: ["Anna"])])
    }

    @Test func aSignedNumberKeepsItsSignInTheSearchText() throws {
        let i = interpreter.interpret("thermometer showing -30 degrees from 2024", in: context)
        let date = try #require(i.candidates.first { if case .dates = $0.payload { true } else { false } })
        #expect(i.query(accepting: [date.id]).texts == ["thermometer showing -30 degrees"])
    }

    @Test func digitsOfAnotherScriptAreNotADate() {
        let text = "party on ٢٠٢٤-٠١-٠١"
        let i = interpreter.interpret(text, in: context)
        #expect(!i.candidates.contains { if case .dates = $0.payload { true } else { false } })
    }

    @Test func aFixedInterpreterAnswersWhatItWasGivenAndNothingElse() {
        let known = interpreter.interpret("videos", in: context)
        let fake = FixedQueryInterpreter([known])
        #expect(fake.interpret("videos", in: context) == known)
        #expect(fake.interpret("cats", in: context).query(accepting: []).texts == ["cats"])
    }

    @Test func deterministicAndUsableAcrossTasks() async {
        let interpreter = self.interpreter, context = self.context
        let texts = ["me and Anna in Paris not at night", "фото из Москвы прошлым летом", "Videos von Lena 2023"]
        let results = await withTaskGroup(of: [Interpretation].self) { group in
            for _ in 0..<4 { group.addTask { texts.map { interpreter.interpret($0, in: context) } } }
            return await group.reduce(into: [[Interpretation]]()) { $0.append($1) }
        }
        #expect(Set(results).count == 1)
    }
}
