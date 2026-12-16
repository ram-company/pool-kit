import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolSearchScan
import PoolSources
import Testing

/// How long a text search takes over an index of a library's size, on seeded random 768-dimension vectors. Off unless
/// `POOL_SEARCH_MEASURE` names the photo counts, as `50000`; it prints what it measured. One run is one process:
/// its first search is the cold one.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["POOL_SEARCH_MEASURE"] != nil))
struct SearchMeasurements {
    @Test func measure() async throws {
        let counts = (ProcessInfo.processInfo.environment["POOL_SEARCH_MEASURE"] ?? "").split(separator: ",").compactMap { Int($0) }
        for count in counts { try await measure(count: count) }
    }

    private func measure(count: Int) async throws {
        let directory = temporaryURL("search-measure")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: PhotoStore.fileName)
        var generator = SeededGenerator(seed: 2312)
        let start = Date(timeIntervalSince1970: 1_600_000_000)
        let target = generator.unitVector(dimension: 768)
        var saving = Duration.zero
        do {
            let writer = try PhotoStore(url: url, signature: "measure")
            // As long as a Photos identifier, so each one is a heap string as in a real library.
            let records = (0..<count).map { index in
                var photo = record(String(format: "%08X-0000-4000-8000-%012X/L0/001", index, index), source: "photos", date: start.addingTimeInterval(Double(index) * 600))
                // Half the library with a place, as a phone's camera roll often has.
                if index.isMultiple(of: 2) { photo.location = Coordinate(latitude: 41 + Double(index % 1_000) / 1_000, longitude: 44) }
                return photo
            }
            _ = try writer.sync(records, source: "photos", position: nil)
            saving = try writer.embedPending(dimension: 768, using: &generator)
        }
        let store = try PhotoStore(url: url, signature: "measure", readOnly: true)
        let search = store.search(texts: ["a dog": target])
        var all = PhotoQuery()
        all.texts = ["a dog"]
        all.limit = 20
        var newerHalf = all
        newerHalf.from = start.addingTimeInterval(Double(count / 2) * 600)

        let clock = ContinuousClock()
        var first: SearchResults?
        let cold = try await clock.measure { first = try await search.results(for: all) }
        let warm = try await median(of: 30) { _ = try await search.results(for: all) }
        let filtered = try await median(of: 30) { _ = try await search.results(for: newerHalf) }
        let progress = try await median(of: 30) { _ = try store.progress() }

        // What a pass does between two searches: one batch of new photos, then the next search.
        let writer = try PhotoStore(url: url, signature: "measure")
        var afterBatch = [Duration]()
        for round in 0..<10 {
            let added = (0..<48).map { record("added-\(round)-\($0)", source: "added", date: start) }
            _ = try writer.sync(added, source: "added-\(round)", position: nil)
            try writer.embedPending(dimension: 768, using: &generator)
            afterBatch.append(try await clock.measure { _ = try await search.results(for: all) })
        }

        let matches = first?.matches ?? []
        print("""
            search, \(count) photos of 768 dimensions, the best 20 for one text
              first search of the process: \(ms(cold))
              next searches: \(ms(warm)) (median of 30)
              among the newer half by date: \(ms(filtered)) (median of 30)
              progress() alone, part of each: \(ms(progress)) (median of 30)
              first search after a batch of 48 new photos: \(ms(afterBatch.sorted()[afterBatch.count / 2])) (median of 10)
              storing the \(count) vectors, 1,000 a commit: \(ms(saving))
              best: \(matches.first?.photo.id ?? "none") at \(matches.first?.score ?? 0), ids \(matches.map(\.photo.id).joined().hashValueStable)
            """)
        #expect(matches.count == 20)
    }

    private func median(of runs: Int, _ work: () async throws -> Void) async throws -> Duration {
        var times = [Duration]()
        for _ in 0..<runs { times.append(try await ContinuousClock().measure(work)) }
        return times.sorted()[runs / 2]
    }

    private func ms(_ duration: Duration) -> String {
        String(format: "%.2f ms", Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1e3)
    }
}

private extension String {
    /// FNV-1a, the same in every process.
    var hashValueStable: String {
        String(utf8.reduce(0xCBF2_9CE4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }, radix: 16)
    }
}
