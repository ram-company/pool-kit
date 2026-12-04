internal import Accelerate
import Foundation
@_spi(PoolCLI) public import PoolModels
@_spi(PoolCLI) public import PoolSearch
import PoolSources

/// The best few distinct matches inside each area. With text, ranked by how well they match
/// (several wordings are averaged; a video counts by its best frame); without, newest first.
/// Near-duplicates (bursts, neighbouring frames) are folded so the matches differ, unless
/// `distinct` is off: then every photo inside comes back, in the same order.
@_spi(PoolCLI) public struct AreaSearch<Failure: Error>: Sendable {
    public typealias Options = AreaSearchOptions

    let index: any SearchIndex<Failure>
    let people: any PeopleLookup<Failure>
    let backend: any EmbeddingBackend<Failure>

    /// `backend` embeds text for the model the index's vectors come from.
    public init(index: any SearchIndex<Failure>, people: any PeopleLookup<Failure>, backend: any EmbeddingBackend<Failure>) {
        self.index = index
        self.people = people
        self.backend = backend
    }

    private struct Candidate {
        var record: PhotoRecord
        var vector: [Float]
        var score: Double?
        var moment: Double?
        var meters: Double
    }

    public func results(_ collection: AreaCollection, options: Options = Options()) async throws(Failure) -> [AreaResult] {
        let target = try await Search<Failure>.ensemble(options.texts, backend: backend)
        var bestFrame = [String: (score: Double, time: Double)]()
        if let target {
            try index.scanFrames { id, time, vector in
                let value = Search<Failure>.dot(target, vector)
                if value > (bestFrame[id]?.score ?? -.infinity) { bestFrame[id] = (value, time) }
            }
        }

        var query = try people.resolving(index.settled(options.filters))
        query.areas = collection.areas
        var byFeature = [Int: [String: Candidate]]()
        var inside = [Int: Set<String>]()
        try index.scan(query, withVectors: true) { record, stored in
            guard let stored, let location = record.location, query.containsPlace(id: record.id, location: location) else { return }
            var vector: [Float]?
            for area in collection.areas {
                guard let meters = area.match(location) else { continue }
                if let existing = byFeature[area.feature]?[record.id], existing.meters <= meters { continue }
                var score: Double?
                var moment: Double?
                if let target {
                    score = Search<Failure>.dot(target, stored)
                    if let frame = bestFrame[record.id], frame.score > score ?? -.infinity {
                        score = frame.score
                        moment = frame.time
                    }
                }
                inside[area.feature, default: []].insert(record.id)
                if let minimum = options.minimumScore, let value = score, value < minimum { continue }
                vector = vector ?? stored.map(Float.init)
                byFeature[area.feature, default: [:]][record.id] = Candidate(
                    record: record, vector: vector ?? [], score: score, moment: moment, meters: meters.rounded(),
                )
            }
        }

        return collection.features.indices.map { feature in
            let candidates = Array((byFeature[feature] ?? [:]).values)
            let ranked = target == nil
                ? candidates.sorted { ($0.record.creationDate ?? .distantPast, $0.record.id) > ($1.record.creationDate ?? .distantPast, $1.record.id) }
                : candidates.sorted { ($0.score ?? -1, $0.record.id) > ($1.score ?? -1, $1.record.id) }
            let name = collection.areas.first { $0.feature == feature }?.name
            let picked = picked(ranked, options: options)
            return AreaResult(
                feature: feature, name: name, count: inside[feature]?.count ?? 0, matches: picked.matches.map(hit), folded: picked.folded,
            )
        }
    }

    private func picked(_ ranked: [Candidate], options: Options) -> (matches: [Candidate], folded: Int) {
        guard options.distinct else { return (Array(ranked.prefix(max(options.perArea, 0))), 0) }
        var kept = [Candidate](), folded = 0
        for candidate in ranked {
            if kept.contains(where: { Double(vDSP.dot($0.vector, candidate.vector)) >= options.duplicateSimilarity }) {
                folded += 1
            } else if kept.count < options.perArea {
                kept.append(candidate)
            }
        }
        return (kept, folded)
    }

    private func hit(_ candidate: Candidate) -> AreaHit {
        AreaHit(
            id: candidate.record.id, kind: candidate.record.kind.rawValue, date: candidate.record.creationDate,
            score: candidate.score.map { ($0 * 10_000).rounded() / 10_000 }, moment: candidate.moment.flatMap { Duration(seconds: ($0 * 10).rounded() / 10) },
            meters: candidate.meters, verified: nil,
            latitude: candidate.record.location?.latitude ?? 0, longitude: candidate.record.location?.longitude ?? 0,
        )
    }
}
