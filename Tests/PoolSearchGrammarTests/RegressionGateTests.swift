import Foundation
@_spi(PoolCLI) import PoolSearch
import PoolSearchGrammar
import Testing

/// The gate: no case may get a filter that hides a photo the person meant, a text with nothing to read must come back
/// byte for byte, and every labelled span must be exact. `regression.jsonl` grows with each harmful case found;
/// `sealed/` was labelled blind and run once on the frozen rules, so its files are never edited.
@Suite struct RegressionGateTests {
    @Test(arguments: ["regression.jsonl", "sealed/en.jsonl", "sealed/de.jsonl", "sealed/ru.jsonl"])
    func noHarmfulFilterAndPassthroughIntact(_ file: String) throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil)).appendingPathComponent(file)
        let runner = GrammarRunner()
        var report = Report(name: file)
        for f in try loadFixtures(url) {
            let start = DispatchTime.now().uptimeNanoseconds
            let (p, shown) = runner.predict(f)
            let latency = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let v = judge(p, f)
            report.add(f, p, v, latency: latency, show: shown)
            #expect(v.harms.isEmpty, "\(f.id) \(f.text): \(v.harms) — \(shown)")
            if let intact = v.passthroughIntact { #expect(intact, "\(f.id) \(f.text) not passed through: \(shown)") }
            if let spans = v.spansExact { #expect(spans, "\(f.id) \(f.text) spans: \(shown)") }
        }
        #expect(report.n > 0)
        print(report.summary)
    }

    /// What a host is offered as already chosen is a subset of what the gate passed: English dates, places and kinds.
    @Test(arguments: ["regression.jsonl", "sealed/en.jsonl", "sealed/de.jsonl", "sealed/ru.jsonl"])
    func measuredRulesOfferOnlyEnglishDatesPlacesAndKinds(_ file: String) throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil)).appendingPathComponent(file)
        let runner = GrammarRunner()
        for f in try loadFixtures(url) {
            let raw = runner.interpreter(for: f).interpret(f.text, in: (f.context ?? .fixtures).context)
            let offered = raw.limitedToMeasuredRules()
            #expect(offered.certain.isSubset(of: raw.certain))
            for c in offered.candidates where c.confidence == .certain {
                switch c.payload {
                case .dates, .place, .kind: break
                default: Issue.record("\(f.id) \(f.text): \(c.payload) offered as chosen")
                }
            }
            if file.hasPrefix("sealed/de") || file.hasPrefix("sealed/ru") { #expect(offered.certain.isEmpty, "\(f.id) \(f.text)") }
            let v = judge(runner.prediction(offered, accepting: offered.certain), f)
            #expect(v.harms.isEmpty, "\(f.id) \(f.text): \(v.harms)")
            if let intact = v.passthroughIntact { #expect(intact, "\(f.id) \(f.text)") }
        }
    }
}
