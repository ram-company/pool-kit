@_spi(PoolCLI) @testable import PoolProfileHead
import Testing

struct FitTallyTests {
    private func add(_ tally: inout FitTally, daysAgo: Int, _ vector: [Float16]) {
        vector.withUnsafeBufferPointer { tally.add(daysAgo: daysAgo, vector: $0) }
    }

    @Test func anItemScoresTheMeanOfItsBestDaysAndADayCountsOnce() {
        var tally = FitTally(items: [[1, 0], [0, 1]])
        for day in 0..<40 { add(&tally, daysAgo: day, [0.1, 0]) }
        for day in 0..<10 { add(&tally, daysAgo: day, [0.9, 0.2]) }
        for _ in 0..<50 { add(&tally, daysAgo: 39, [0.5, 1]) }
        let scores = tally.scores()
        #expect(tally.days == 40)
        #expect(abs(scores[0] - (10 * 0.9 + 0.5 + 9 * 0.1) / 20) < 1e-3)
        #expect(abs(scores[1] - (1 + 10 * 0.2) / 20) < 1e-3)
    }

    @Test func photosOutsideTheWindowOrOfAnotherSizeAreIgnored() {
        var tally = FitTally(items: [[1, 0]])
        add(&tally, daysAgo: FitTally.window * 7, [1, 0])
        add(&tally, daysAgo: -1, [1, 0])
        add(&tally, daysAgo: 3, [1, 0, 0])
        #expect(tally.days == 0)
        #expect(tally.scores() == [0])
        #expect(FitTally(items: []).scores().isEmpty)
    }

    @Test func barsBringAScoreToOneScale() {
        #expect(FitBars.siglip2Text.fit(0.071) == 0.25)
        #expect(abs(FitBars.siglip2Text.fit(0.099) - 0.75) < 1e-9)
        #expect(FitBars.siglip2Text.fit(0.3) == 1)
        #expect(FitBars.siglip2Image.fit(0.2) == 0)
        #expect(abs(FitBars.siglip2Image.fit(0.7605) - 0.5) < 1e-9)
    }
}
