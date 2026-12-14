import Foundation
import PoolProfile
@_spi(PoolCLI) @testable import PoolProfileHead

/// A head over one dimension per signal: a photo whose vector is 1 in a signal's dimension shows that signal and
/// no other. Holders show a signal in about a third of their weeks, everyone else in about one in a hundred.
enum Fixture {
    static let signals = ProfileRecipe.signals(of: .current)

    static func json(catalog: String = ProfileCatalog.current.version, signals: [String] = signals, dimension: Int? = nil, photos: Int = 1, unit: String = "week", strong: Float? = nil) -> Data {
        let dimension = dimension ?? signals.count
        var rows = [Float16]()
        for index in signals.indices {
            rows += (0..<dimension).map { $0 == index ? 10 : 0 } + [-5]
        }
        return try! JSONSerialization.data(withJSONObject: [
            "revision": 1, "catalog": catalog, "model": "siglip2", "dimension": dimension,
            "signals": signals.map { name -> [String: Any] in
                var signal: [String: Any] = ["name": name, "bar": 0, "photos": photos, "unit": unit, "prior": 0.3, "holder": ["a": 6, "b": 12], "other": ["a": 1, "b": 99]]
                if let strong { signal["strong"] = strong }
                return signal
            },
            "weights": rows.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString(),
        ])
    }

    static let head = try! ProfileHead(json: json())
}

extension ProfileEvidence {
    /// Adds one photo a day that shows `signals` (none: a photo of nothing the head knows), with a score of
    /// `strength` times 10 less 5. Without `taken`, each photo is taken ten minutes after the one added before.
    mutating func add(_ signals: [String] = [], daysAgo: Int, country: String? = nil, id: String? = nil, strength: Float16 = 1, taken: Double? = nil) {
        var vector = [Float16](repeating: 0, count: Fixture.signals.count)
        for signal in signals { vector[Fixture.signals.firstIndex(of: signal)!] = strength }
        vector.withUnsafeBufferPointer { add(id: id ?? "photo-\(daysAgo)-\(signals.joined())", daysAgo: daysAgo, taken: taken ?? Double(photos) * 600, country: country, vector: $0) }
    }

    /// A library with a photo of nothing on each of `days` days, one every `step` days from today.
    static func library(days: Int = 200, every step: Int = 3) -> ProfileEvidence {
        var evidence = ProfileEvidence(head: Fixture.head)
        for day in 0..<days { evidence.add(daysAgo: day * step) }
        return evidence
    }

    /// Entries counted back from 1 July 2026 in UTC.
    func entries(for traits: [ProfileTrait], coverage: IndexCoverage) -> [PhotoProfile.Entry] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return entries(for: traits, coverage: coverage, today: calendar.date(from: DateComponents(year: 2026, month: 7, day: 1))!, calendar: calendar)
    }

    func value(_ trait: ProfileTrait, coverage: IndexCoverage = .whole) -> ProfileValue { entries(for: [trait], coverage: coverage)[0].value }
}

extension IndexCoverage {
    /// An index with nothing left to embed.
    static let whole: IndexCoverage = {
        var coverage = IndexCoverage()
        coverage.isComplete = true
        return coverage
    }()

    /// `indexed` of every `listed` photos have a vector, one photo listed a day for three years, newest indexed first.
    static func partial(_ indexed: Int, of listed: Int = ProfileEvidence.window * 7) -> IndexCoverage {
        var coverage = IndexCoverage()
        for day in 0..<listed {
            coverage.list(daysAgo: day)
            if day < indexed { coverage.index(daysAgo: day) }
        }
        return coverage
    }
}
