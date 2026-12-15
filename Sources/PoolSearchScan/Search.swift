internal import Accelerate
import Foundation
@_spi(PoolCLI) public import PoolModels
@_spi(PoolCLI) public import PoolSearch
import PoolSources

/// Runs a `PhotoQuery` against an index: its filters and region boxes first, then exact region
/// tests, then the model's scores over what is left.
@_spi(PoolCLI) public struct Search<Failure: Error>: Sendable {
    let index: any SearchIndex<Failure>
    let people: any PeopleLookup<Failure>
    let model: SearchModel
    let backend: any EmbeddingBackend<Failure>
    /// Whether an indexer holds the index's lock: while one does, a semantic search before the
    /// first vector is not refused as never indexed.
    let isIndexing: @Sendable () -> Bool

    /// `backend` embeds text for `model`, the model the index's vectors come from.
    public init(
        index: any SearchIndex<Failure>, people: any PeopleLookup<Failure>, model: SearchModel, backend: any EmbeddingBackend<Failure>,
        isIndexing: @escaping @Sendable () -> Bool,
    ) {
        self.index = index
        self.people = people
        self.model = model
        self.backend = backend
        self.isIndexing = isIndexing
    }

    /// Where and when each located photo that `query`'s filters leave in was taken, newest first, with or without a
    /// vector: its filters, words and people among them, are settled and its regions tested exactly, as for
    /// `results(for:)`. What ranks or pages a search is not used: texts, `similarTo`, excluded texts, a minimum
    /// score, `distinct`, the order, the limit and the offset.
    /// Needs no model: the index and who its people are suffice.
    public static func locations(
        for query: PhotoQuery, in index: any SearchIndex<Failure>, people: any PeopleLookup<Failure>,
    ) throws(SearchError<Failure>) -> [PhotoLocation] {
        do throws(QueryError) {
            try query.requireNoConflicts()
            try query.requireReadableFilters()
        } catch {
            throw .invalidQuery(error)
        }
        do throws(Failure) {
            let query = try people.resolving(index.settled(query))
            return try index.locations(query).filter { query.containsExactly(id: $0.id, location: $0.coordinate) }
        } catch {
            throw .failed(error)
        }
    }

    public func results(for query: PhotoQuery) async throws(SearchError<Failure>) -> SearchResults {
        let valid: PhotoQuery
        do throws(QueryError) { valid = try query.validated() } catch { throw .invalidQuery(error) }
        let query = try wrapped(people.resolving(index.settled(valid)))
        let coverage = try wrapped(index.progress())
        let partial = !coverage.isComplete
        if query.hasSemanticPart, coverage.embedded == 0, coverage.total > 0, !isIndexing() {
            throw .notIndexed(model: model.id)
        }
        if query.hasSemanticPart, partial, !query.allowPartial { throw .indexing(coverage) }

        var textTargets = [[Float]]()
        for text in query.texts { textTargets.append(Self.normalized(try await wrappedAsync(await backend.embed(text: text)))) }
        // With `.any` each text scores on its own, so there is no one target: a photo scores its closest text.
        let byClosestText = query.textMatch == .any && textTargets.count > 1
        let target: [Float]?
        if let ensemble = Self.ensemble(of: textTargets) {
            target = ensemble
        } else if let id = query.similarTo {
            guard let vector = try wrapped(index.vector(for: id)) else {
                throw try wrapped(index.records(ids: [id])).isEmpty ? .notFound(id) : .indexing(coverage)
            }
            target = Self.normalized(vector)
        } else {
            target = nil
        }

        var excluded = [[Float]]()
        for text in query.excludedTexts { excluded.append(Self.normalized(try await wrappedAsync(await backend.embed(text: text)))) }
        let hybrid = query.hybrid
        let textRanks = hybrid ? try wrapped(index.wordRanks(for: query.texts, limit: Self.fusionDepth)) : [:]
        let byScore = query.sort == .relevance && target != nil
        /// A picture's score in this search: to the one target, or to the closest text.
        func closeness(of vector: UnsafeBufferPointer<Float16>, to target: [Float]) -> Double {
            byClosestText ? Self.dots(textTargets, vector).max() ?? 0 : Self.dot(target, vector)
        }
        // A video's score is its best frame's; frames are few thousand videos, so a map is cheap.
        var bestFrame = [String: (score: Double, time: Double, excluded: Double)]()
        // Each text's best frame, for `Match.textScores`.
        var bestFramePerText = [String: [Double]]()
        // Only a video has frames: a search among other kinds reads none.
        let amongVideos = query.kinds.isEmpty || query.kinds.contains(.video) || query.kinds.contains(.screenRecording)
        if let target, amongVideos {
            try wrapped(
                index.scanFrames { id, time, vector in
                    let value = closeness(of: vector, to: target)
                    if value > (bestFrame[id]?.score ?? -.infinity) {
                        bestFrame[id] = (value, time, excluded.reduce(-.infinity) { max($0, Self.dot($1, vector)) })
                    }
                    let scores = Self.dots(textTargets, vector)
                    bestFramePerText[id] = bestFramePerText[id].map { zip($0, scores).map { max($0, $1) } } ?? scores
                })
        }

        /// Where a photo stands in this search; nil when a place, a region, the score floor or an
        /// excluded text rules it out.
        func standing(of id: String, at location: Coordinate?, vector: UnsafeBufferPointer<Float16>?) -> (score: Double?, area: AreaMatch?, moment: Duration?)? {
            guard id != query.similarTo, query.containsExactly(id: id, location: location) else { return nil }
            let area = location.flatMap { Self.nearestArea(query.areas, to: $0) }
            guard let target, let vector else { return (nil, area, nil) }
            let scored = scored(closeness(of: vector, to: target), frame: bestFrame[id]) { excluded.reduce(-.infinity) { max($0, Self.dot($1, vector)) } }
            return scored.map { ($0.score, area, $0.moment) }
        }

        /// A picture's own score and its video's best frame as one: the better of the two, with the frame's moment
        /// when it wins; nil under the score floor, or when an excluded text is closer. An excluded text is compared
        /// with the picture the score came from: the frame's, or `ownExcluded`, the picture's own closest.
        func scored(_ own: Double, frame: (score: Double, time: Double, excluded: Double)?, against ownExcluded: () -> Double) -> (score: Double, moment: Duration?)? {
            var value = own, moment: Duration?, against: Double
            if let frame, frame.score > value {
                (value, moment, against) = (frame.score, Duration(seconds: frame.time), frame.excluded)
            } else {
                against = ownExcluded()
            }
            if let minimum = query.minimumScore, value < minimum { return nil }
            return against > value ? nil : (value, moment)
        }

        /// The best `k` by score with the photos the words found, and how many passed: every row's id, place and vector read.
        func scanned(best k: Int) throws(SearchError<Failure>) -> (best: [Candidate], fromText: [Candidate], totalCount: Int) {
            var best = TopK<Candidate>(capacity: k) { a, b in a.score != b.score ? a.score > b.score : a.id < b.id }
            var fromText = [Candidate](), totalCount = 0
            try wrapped(
                index.scanVectors(query) { id, location, vector in
                    guard let standing = standing(of: id, at: location, vector: vector), let score = standing.score else { return }
                    totalCount += 1
                    let candidate = Candidate(id: id, score: score, area: standing.area, moment: standing.moment)
                    if textRanks[id] != nil { fromText.append(candidate) }
                    best.insert(candidate)
                })
            return (best.sorted, fromText, totalCount)
        }

        /// `scanned(best:)` for an index that scans by row: no photo is asked its id until it is among the best. Nil
        /// from an index that cannot.
        func scannedByRow(best k: Int) throws(SearchError<Failure>) -> (best: [Candidate], fromText: [Candidate], totalCount: Int)? {
            guard let target, let rows = index as? any RowScanning<Failure> else { return nil }
            return try wrapped(
                rows.scanningRows(query) { scan -> (best: [Candidate], fromText: [Candidate], totalCount: Int) in
                    // The few photos a search knows by id, as rows.
                    let similar = try query.similarTo.flatMap { try scan.rows([$0])[$0] }
                    let frames = Dictionary(uniqueKeysWithValues: try scan.rows(Array(bestFrame.keys)).compactMap { id, row in bestFrame[id].map { (row, $0) } })
                    let testsPlace = query.hasRegion || !query.resolution.placeAreas.isEmpty, areas = query.areas
                    let filedUnderPlace = query.resolution.placeAreas.isEmpty ? [] : Set(try scan.rows(Array(query.resolution.placeNamedIDs)).values)
                    let foundByWords = Set(try scan.rows(Array(textRanks.keys)).values)

                    // Photos that tie with the last of the best stay until their ids settle the order.
                    var best = TopK<Scored>(capacity: k, keepingTies: { $0.score == $1.score }) { a, b in a.score != b.score ? a.score > b.score : a.row < b.row }
                    var fromText = [Scored](), totalCount = 0, leastOfBest = -Double.infinity
                    let targets = byClosestText ? textTargets : [target], widened = WidenedRow(dimension: target.count)
                    try scan.vectors { row, location, vector in
                        guard row != similar, !testsPlace || query.containsExactly(filedUnderPlace: filedUnderPlace.contains(row), location: location) else { return }
                        widened.take(vector)
                        guard let scored = scored(widened.closest(of: targets), frame: frames.isEmpty ? nil : frames[row], against: { widened.closest(of: excluded) }) else { return }
                        totalCount += 1
                        let byWords = !foundByWords.isEmpty && foundByWords.contains(row)
                        // Nearly every photo scores under the last of the best: it is counted and nothing more.
                        guard byWords || !(scored.score < leastOfBest) else { return }
                        let candidate = Scored(row: row, score: scored.score, area: areas.isEmpty ? nil : location.flatMap { Self.nearestArea(areas, to: $0) }, moment: scored.moment)
                        if byWords { fromText.append(candidate) }
                        best.insert(candidate)
                        if best.sorted.count >= k { leastOfBest = best.sorted[k - 1].score }
                    }
                    let ids = try scan.ids((best.sorted + fromText).map(\.row))
                    func candidate(_ scored: Scored) -> Candidate? {
                        ids[scored.row].map { Candidate(id: $0, score: scored.score, area: scored.area, moment: scored.moment) }
                    }
                    let ordered = best.sorted.compactMap(candidate).sorted { a, b in a.score != b.score ? a.score > b.score : a.id < b.id }
                    return (Array(ordered.prefix(k)), fromText.compactMap(candidate), totalCount)
                })
        }

        /// The best `depth` photos in order, and how many passed the filters.
        func ranking(depth: Int) throws(SearchError<Failure>) -> (ranked: [Match], totalCount: Int) {
            // Fusion always works on the same pool, so what a page holds does not depend on which page it is.
            let k = max(depth, hybrid ? Self.fusionDepth : 0)
            var totalCount = 0
            var foundByWords = [String: Match]()
            var top: TopK<Match>
            if byScore {
                // Score first without rows, then read the winners'.
                let best: [Candidate], fromText: [Candidate]
                if let scored = try scannedByRow(best: k) { (best, fromText, totalCount) = scored } else { (best, fromText, totalCount) = try scanned(best: k) }
                let records = Dictionary(
                    try wrapped(index.records(ids: Array(Set(best.map(\.id) + fromText.map(\.id))))).map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first })
                func match(_ candidate: Candidate) -> Match? {
                    records[candidate.id].map { Match(photo: $0, score: candidate.score, area: candidate.area, moment: candidate.moment) }
                }
                top = TopK<Match>(capacity: k) { _, _ in false }
                top.replace(with: best.compactMap(match))
                for candidate in fromText { foundByWords[candidate.id] = match(candidate) }
            } else {
                top = TopK<Match>(capacity: k) { a, b in
                    let dateA = a.photo.creationDate, dateB = b.photo.creationDate
                    if dateA != dateB {
                        return query.sort == .oldest
                            ? (dateA ?? .distantFuture) < (dateB ?? .distantFuture)
                            : (dateA ?? .distantPast) > (dateB ?? .distantPast)
                    }
                    // A total order, so offset pages never repeat or skip tied photos.
                    return a.photo.id < b.photo.id
                }
                try wrapped(
                    index.scan(query, withVectors: target != nil) { record, vector in
                        guard let standing = standing(of: record.id, at: record.location, vector: vector) else { return }
                        totalCount += 1
                        top.insert(Match(photo: record, score: standing.score, area: standing.area, moment: standing.moment))
                    })
            }
            guard hybrid else { return (top.sorted, totalCount) }
            let head = Array(top.sorted.prefix(Self.fusionDepth))
            let withWords = try wrapped(index.withWords(among: head.map(\.photo.id) + foundByWords.keys))
            let fused = Self.fused(head, foundByWords: foundByWords, textRanks: textRanks, withWords: withWords)
            let lifted = Set(fused.map(\.photo.id))
            return (fused + top.sorted.dropFirst(Self.fusionDepth).filter { !lifted.contains($0.photo.id) }, totalCount)
        }

        let wanted = query.offset + query.limit
        // Folding needs candidates beyond the page to fill it after near-duplicates go.
        var depth = wanted * (query.distinct ? 4 : 1)
        var (ranked, totalCount) = try ranking(depth: depth)
        if query.distinct {
            // One past the page says whether a next page holds anything.
            var kept = try distinct(ranked, upTo: wanted + 1)
            // The pool ran out before that while more photos pass the filters: look deeper.
            while kept.count <= wanted, ranked.count < totalCount {
                depth *= 4
                (ranked, totalCount) = try ranking(depth: depth)
                kept = try distinct(ranked, upTo: wanted + 1)
            }
            ranked = kept
        }
        let page = try scoredPerText(
            reasoned(Array(ranked.dropFirst(query.offset).prefix(query.limit)), for: query), targets: textTargets, frames: bestFramePerText)
        let hasMore = query.distinct ? ranked.count > wanted : totalCount > query.offset + page.count
        var results = SearchResults(matches: page, totalCount: totalCount, hasMore: hasMore, coverage: coverage, partial: partial)
        results.filterCoverage = try wrapped(index.filterCoverage(for: query))
        results.resolved = query.resolution.resolvedPlaces
        results.resolvedFilters = query.resolution.resolvedFilters
        return results
    }

    /// The page with why each photo is on it, from what the settled `query` asked and the index holds,
    /// whichever way it ranked. A photo that passed a `words` filter holds every one of its words, so only the
    /// search text's words are read from its text.
    private func reasoned(_ page: [Match], for query: PhotoQuery) throws(SearchError<Failure>) -> [Match] {
        let ids = page.map(\.photo.id)
        let asked = query.words.sorted().flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        let found = query.texts.isEmpty || ids.isEmpty ? [:] : try wrapped(index.wordsFound(of: query.texts, in: ids))
        let categories = query.categories.isEmpty ? [:] : try wrapped(index.categories(of: ids))
        return page.map { match in
            var match = match
            let ranked = (found[match.photo.id] ?? []).filter { word in !asked.contains { $0.caseInsensitiveCompare(word) == .orderedSame } }
            if !asked.isEmpty || !ranked.isEmpty { match.reasons.append(.words(asked + ranked)) }
            if let place = Self.place(of: match.photo, for: query) { match.reasons.append(.place(place)) }
            if query.from != nil || query.to != nil { match.reasons.append(.dates(from: query.from, to: query.to)) }
            if let category = categories[match.photo.id] { match.reasons.append(.category(category)) }
            return match
        }
    }

    /// The place a photo passed the query's place filter by: its own place when it is filed under a name asked
    /// for, or the name of the outline it lies inside. Nil without a place filter.
    static func place(of photo: PhotoRecord, for query: PhotoQuery) -> String? {
        guard !query.places.isEmpty || !query.resolution.placeAreas.isEmpty else { return nil }
        if query.resolution.placeAreas.isEmpty || query.resolution.placeNamedIDs.contains(photo.id) { return photo.place }
        guard let location = photo.location else { return nil }
        return query.resolution.placeAreas.first { $0.match(location) != nil }?.name
    }

    /// `query` as a plain text search runs it: ranked by words too once the index holds text read from
    /// any photo. A query with no search text, or in date order, has nothing to rank by words and stays as it is.
    public func rankedByWordsWhenRead(_ query: PhotoQuery) throws(SearchError<Failure>) -> PhotoQuery {
        guard !query.hybrid, !query.texts.isEmpty, query.sort == .relevance else { return query }
        var query = query
        query.hybrid = try wrapped(index.holdsReadText())
        return query
    }

    /// A photo scored before its row is read.
    private struct Candidate { let id: String; let score: Double; let area: AreaMatch?; let moment: Duration? }

    /// A photo scored by its row, before its id is read.
    private struct Scored { let row: Int64; let score: Double; let area: AreaMatch?; let moment: Duration? }

    /// How many results by vector and by words take part in hybrid fusion.
    static var fusionDepth: Int { 1000 }

    /// Reciprocal rank fusion (k = 60) among the photos that have words (text read from them, or a
    /// description): each list adds 1 / (60 + rank), so a photo both lists rank well rises, and one
    /// only its words find can still enter. Scores stay the image similarity; `fusion` carries the
    /// value that ordered each photo with words.
    ///
    /// `byVector` is the fusion pool, the first `fusionDepth` photos by image. Inside it a photo
    /// without words keeps its place, so a library that is partly read ranks no worse than images
    /// alone. A photo `foundByWords` from beyond the pool joins it, so the image ranking after the
    /// pool starts that many places later, in its own order.
    static func fused(_ byVector: [Match], foundByWords: [String: Match], textRanks: [String: Int], withWords: Set<String>) -> [Match] {
        let present = Set(byVector.map(\.photo.id))
        let byImage = (byVector + foundByWords.values.filter { !present.contains($0.photo.id) })
            .sorted { ($0.score ?? -1, $1.photo.id) > ($1.score ?? -1, $0.photo.id) }
        let wordy = byImage.filter { withWords.contains($0.photo.id) }
        let imageRank = Dictionary(uniqueKeysWithValues: wordy.enumerated().map { ($1.photo.id, $0 + 1) })
        func fusion(_ match: Match) -> Double {
            1 / Double(60 + (imageRank[match.photo.id] ?? wordy.count))
                + (textRanks[match.photo.id].map { 1 / Double(60 + $0) } ?? 0)
        }
        var reordered = wordy.map { match in
            var match = match
            match.fusion = fusion(match)
            return match
        }.sorted { a, b in
            let (fa, fb) = (a.fusion ?? 0, b.fusion ?? 0)
            return fa != fb ? fa > fb : a.photo.id < b.photo.id
        }.makeIterator()
        return byImage.map { withWords.contains($0.photo.id) ? reordered.next() ?? $0 : $0 }
    }

    /// Two photos this similar are one moment; measured on area review sheets.
    static var duplicateSimilarity: Float { 0.9 }

    /// The first `count` photos of `ranked` after each group of near-duplicates folds into its first.
    private func distinct(_ ranked: [Match], upTo count: Int) throws(SearchError<Failure>) -> [Match] {
        var kept = [(match: Match, vector: [Float])]()
        var vectors = [String: [Float]](), read = 0
        for (position, match) in ranked.enumerated() {
            if kept.count == count { break }
            if position == read {
                let run = ranked[read..<min(read + Self.foldingRun, ranked.count)]
                vectors = try storedVectors(of: run.map(\.photo.id))
                read += run.count
            }
            // A photo without a vector yet has no look to compare: it stays.
            let vector = vectors[match.photo.id] ?? []
            if kept.allSatisfy({ $0.vector.isEmpty || vector.isEmpty || vDSP.dot($0.vector, vector) < Self.duplicateSimilarity }) { kept.append((match, vector)) }
        }
        return kept.map(\.match)
    }

    /// How many ranked photos' vectors folding reads at a time.
    private static var foldingRun: Int { 64 }

    /// The stored vector of each of `ids` that has one, at unit length: in one read from an index that scans by row,
    /// else one by one.
    private func storedVectors(of ids: [String]) throws(SearchError<Failure>) -> [String: [Float]] {
        if let rows = index as? any RowScanning<Failure>, let stored = try wrapped(rows.scanningRows(PhotoQuery()) { try $0.stored(ids) }) {
            return stored.mapValues(Self.normalized)
        }
        var vectors = [String: [Float]]()
        for id in ids { vectors[id] = try wrapped(index.vector(for: id)).map(Self.normalized) }
        return vectors
    }

    /// Each match's score to each text, from its stored vector and, for a video, each text's best frame.
    private func scoredPerText(_ page: [Match], targets: [[Float]], frames: [String: [Double]]) throws(SearchError<Failure>) -> [Match] {
        guard !targets.isEmpty else { return page }
        let vectors = try storedVectors(of: page.map(\.photo.id))
        return page.map { match in
            var match = match
            let fromPhoto = vectors[match.photo.id].map { vector in targets.map { Double(vDSP.dot($0, vector)) } }
            switch (fromPhoto, frames[match.photo.id]) {
            case (let photo?, let frames?): match.textScores = zip(photo, frames).map { max($0, $1) }
            case (let photo?, nil): match.textScores = photo
            case (nil, let frames?): match.textScores = frames
            case (nil, nil): match.textScores = targets.count == 1 ? match.score.map { [$0] } ?? [] : []
            }
            return match
        }
    }

    /// The wordings' average direction: steadier than any single wording. Nil without text.
    static func ensemble(_ texts: [String], backend: any EmbeddingBackend<Failure>) async throws(Failure) -> [Float]? {
        var vectors = [[Float]]()
        for text in texts { vectors.append(normalized(try await backend.embed(text: text))) }
        return ensemble(of: vectors)
    }

    /// The average direction of unit vectors; nil without any.
    static func ensemble(of vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first else { return nil }
        return normalized(vectors.dropFirst().reduce(first) { vDSP.add($0, $1) })
    }

    private static func nearestArea(_ areas: [Area], to point: Coordinate) -> AreaMatch? {
        var best: AreaMatch?
        for (index, area) in areas.enumerated() {
            guard let meters = area.match(point), meters < (best?.meters ?? .infinity) else { continue }
            best = AreaMatch(index: index, name: area.name, meters: meters.rounded())
        }
        return best
    }

    /// Cosine similarity: the engine's vectors are unit length, so a dot product with the
    /// unit-length target, read straight from the stored half floats.
    static func dot(_ target: [Float], _ vector: UnsafeBufferPointer<Float16>) -> Double {
        guard target.count == vector.count, let halves = vector.baseAddress else { return 0 }
        // Widen the half floats and multiply with Accelerate: several times faster than a scalar loop.
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: target.count) { floats in
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: halves), height: 1, width: vImagePixelCount(target.count), rowBytes: target.count * 2)
            var destination = vImage_Buffer(data: floats.baseAddress, height: 1, width: vImagePixelCount(target.count), rowBytes: target.count * 4)
            vImageConvert_Planar16FtoPlanarF(&source, &destination, vImage_Flags(kvImageNoFlags))
            var sum: Float = 0
            vDSP_dotpr(target, 1, floats.baseAddress!, 1, &sum, vDSP_Length(target.count))
            return Double(sum)
        }
    }

    /// Cosine similarity to each of `targets`, widening the stored half floats once.
    package static func dots(_ targets: [[Float]], _ vector: UnsafeBufferPointer<Float16>) -> [Double] {
        guard let first = targets.first, first.count == vector.count, let halves = vector.baseAddress else { return targets.map { _ in 0 } }
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: first.count) { floats in
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: halves), height: 1, width: vImagePixelCount(first.count), rowBytes: first.count * 2)
            var destination = vImage_Buffer(data: floats.baseAddress, height: 1, width: vImagePixelCount(first.count), rowBytes: first.count * 4)
            vImageConvert_Planar16FtoPlanarF(&source, &destination, vImage_Flags(kvImageNoFlags))
            return targets.map { target in
                guard target.count == first.count else { return 0 }
                var sum: Float = 0
                vDSP_dotpr(target, 1, floats.baseAddress!, 1, &sum, vDSP_Length(target.count))
                return Double(sum)
            }
        }
    }

    /// `vector` at unit length; a vector of zeros as it is.
    public static func normalized(_ vector: [Float]) -> [Float] {
        let norm = sqrt(vDSP.sumOfSquares(vector))
        return norm > 0 ? vDSP.divide(vector, norm) : vector
    }

    /// Runs a call into the index or the people lookup, wrapping what it throws.
    private func wrapped<T>(_ call: @autoclosure () throws(Failure) -> T) throws(SearchError<Failure>) -> T {
        do throws(Failure) { return try call() } catch { throw .failed(error) }
    }

    private func wrappedAsync<T>(_ call: @autoclosure () async throws(Failure) -> T) async throws(SearchError<Failure>) -> T {
        do throws(Failure) { return try await call() } catch { throw .failed(error) }
    }
}

/// The best `capacity` elements seen so far, by `areInIncreasingOrder` (best first). Memory stays
/// at `capacity` however many elements stream past.
struct TopK<Element> {
    private(set) var sorted: [Element] = []
    let capacity: Int
    let areInIncreasingOrder: (Element, Element) -> Bool
    /// Elements the order sets apart only for now: those tied with the last of the best stay, beyond `capacity`.
    let areTied: (Element, Element) -> Bool

    init(capacity: Int, keepingTies areTied: @escaping (Element, Element) -> Bool = { _, _ in false }, by areInIncreasingOrder: @escaping (Element, Element) -> Bool) {
        self.capacity = capacity
        self.areInIncreasingOrder = areInIncreasingOrder
        self.areTied = areTied
        sorted.reserveCapacity(capacity + 1)
    }

    /// Takes an already ordered list as is.
    mutating func replace(with ordered: [Element]) {
        sorted = Array(ordered.prefix(capacity))
    }

    mutating func insert(_ element: Element) {
        if sorted.count >= capacity, let last = sorted.last, !areInIncreasingOrder(element, last), !areTied(element, last) { return }
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if areInIncreasingOrder(sorted[mid], element) { low = mid + 1 } else { high = mid }
        }
        sorted.insert(element, at: low)
        while sorted.count > capacity, capacity == 0 || !areTied(sorted[capacity - 1], sorted[sorted.count - 1]) { sorted.removeLast() }
    }
}

/// One stored vector as floats, in memory a whole scan reuses: a scan that widens each of tens of thousands of rows
/// into memory of its own spends more on the memory than on the scores. The arithmetic is `Search.dot`'s, half floats
/// widened and then one dot product, so a photo scores the same to the last bit either way.
private final class WidenedRow {
    private let floats: UnsafeMutablePointer<Float>
    private let dimension: Int
    /// Whether the vector taken last has the targets' length: one of another length scores nothing.
    private var fits = false

    init(dimension: Int) {
        self.dimension = dimension
        floats = .allocate(capacity: max(dimension, 1))
    }

    deinit { floats.deallocate() }

    func take(_ vector: UnsafeBufferPointer<Float16>) {
        fits = vector.count == dimension && vector.baseAddress != nil
        guard fits else { return }
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: vector.baseAddress), height: 1, width: vImagePixelCount(dimension), rowBytes: dimension * 2)
        var destination = vImage_Buffer(data: floats, height: 1, width: vImagePixelCount(dimension), rowBytes: dimension * 4)
        vImageConvert_Planar16FtoPlanarF(&source, &destination, vImage_Flags(kvImageNoFlags))
    }

    /// The closest of `targets` to the vector taken last; minus infinity without targets.
    func closest(of targets: [[Float]]) -> Double {
        targets.reduce(-.infinity) { closest, target in
            guard fits, target.count == dimension else { return max(closest, 0) }
            var sum: Float = 0
            vDSP_dotpr(target, 1, floats, 1, &sum, vDSP_Length(dimension))
            return max(closest, Double(sum))
        }
    }
}
