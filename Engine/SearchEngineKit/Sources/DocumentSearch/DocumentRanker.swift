public import Foundation

// MARK: - DocumentRanker

/// Pure in-memory BM25 ranker for document search, the rollback path beside the
/// on-disk FTS5 index. Both share `recencyBoost`, gated by
/// `localSearchRecencyBoostEnabled`, so their ordering stays identical.
public nonisolated struct DocumentRanker: Sendable {

    // MARK: Types

    public struct PreparedCorpus: Sendable {
        public var count: Int {
            entries.count
        }

        public var isEmpty: Bool {
            entries.isEmpty
        }

        fileprivate let entries: [PreparedEntry]
        fileprivate let postingsByTerm: [String: [BM25Posting]]
        fileprivate let averageDocumentLength: Double

    }

    fileprivate struct BM25Posting: Sendable {
        let entryIndex: Int
        let frequency: Int
    }

    fileprivate struct PreparedEntry: Sendable {
        let document: SearchDocument
        let bm25Length: Int
        let fieldTokens: [String: Set<String>]
    }

    private struct PreparedEntryBuildResult: Sendable {
        let entry: PreparedEntry
        let bm25TermFrequencies: [String: Int]
    }

    private struct RankedResult: Sendable {
        let document: SearchDocument
        let score: Double
        let rankingScore: Double
        let matchedFields: [String]
    }

    private struct BM25Score: Sendable {
        let raw: Double
        let normalized: Double
    }

    private struct BM25Scores: Sendable {
        let scores: [String: BM25Score]
        let topRawScore: Double
        let scoredEntryIndices: [Int]
    }

    // MARK: Static Properties

    private static let secondsPerDay: TimeInterval = 24 * 60 * 60
    private static let fieldOrder = [
        "title",
        "description",
        "category",
        "topics",
        "intent",
        "memoryType",
        "emotionalWeight",
    ]

    // MARK: Properties

    private let options: SearchDocumentIndexOptions

    // MARK: Lifecycle

    public init(options: SearchDocumentIndexOptions = SearchDocumentIndexOptions()) {
        self.options = options
    }

    /// The single recency curve every local-search path uses: a linear ramp that
    /// decays to zero across `recencyBoostWindowDays`. Shared so the in-memory
    /// ranker and the on-disk FTS path can never drift apart.
    public static func recencyBoost(importedAt: Date?,
                                    searchedAt: Date,
                                    options: SearchDocumentIndexOptions,
                                    enabled: Bool) -> Double {
        guard enabled,
              options.recencyWeight > 0,
              options.recencyBoostWindowDays > 0,
              let importedAt else {
            return 0
        }
        let ageDays = max(0, searchedAt.timeIntervalSince(importedAt)) / secondsPerDay
        guard ageDays < options.recencyBoostWindowDays else {
            return 0
        }
        return options.recencyWeight * max(0, 1 - ageDays / options.recencyBoostWindowDays)
    }

    // MARK: Functions

    public func prepare(documents: [SearchDocument]) -> PreparedCorpus {
        let preparedResults = documents.map(preparedEntry(for:))
        let prepared = preparedResults.map(\.entry)
        let totalLength = prepared.reduce(0) { $0 + $1.bm25Length }
        let averageDocumentLength = max(1, Double(totalLength) / Double(max(prepared.count, 1)))
        var postingsByTerm = [String: [BM25Posting]]()
        for (entryIndex, result) in preparedResults.enumerated() {
            for (term, frequency) in result.bm25TermFrequencies {
                postingsByTerm[term, default: []].append(
                    BM25Posting(entryIndex: entryIndex, frequency: frequency)
                )
            }
        }
        return PreparedCorpus(
            entries: prepared,
            postingsByTerm: postingsByTerm,
            averageDocumentLength: averageDocumentLength,
        )
    }

    public func rankText(documents: [SearchDocument],
                         query: String,
                         limit: Int,
                         searchedAt: Date,
                         recencyBoostEnabled: Bool) -> [SearchDocumentResult] {
        guard limit > 0 else {
            return []
        }
        return rankText(
            preparedCorpus: prepare(documents: documents),
            query: query,
            limit: limit,
            searchedAt: searchedAt,
            recencyBoostEnabled: recencyBoostEnabled,
        )
    }

    public func rankText(preparedCorpus: PreparedCorpus,
                         query: String,
                         limit: Int,
                         searchedAt: Date,
                         recencyBoostEnabled: Bool) -> [SearchDocumentResult] {
        guard !preparedCorpus.isEmpty, limit > 0 else {
            return []
        }
        let queryTerms = queryTerms(for: query)
        guard !queryTerms.isEmpty else {
            return []
        }
        let textScores = bm25Scores(queryTerms: queryTerms, corpus: preparedCorpus)
        guard textScores.topRawScore > 0 else {
            return []
        }

        let rankedResults = textScores.scoredEntryIndices.compactMap { entryIndex -> RankedResult? in
            let entry = preparedCorpus.entries[entryIndex]
            guard let textScore = textScores.scores[entry.document.id], textScore.raw > 0 else {
                return nil
            }
            let rankingScore = textScore.normalized + recencyBoost(
                for: entry.document.importedAt,
                searchedAt: searchedAt,
                recencyBoostEnabled: recencyBoostEnabled,
            )
            return RankedResult(
                document: entry.document,
                score: textScore.normalized,
                rankingScore: rankingScore,
                matchedFields: matchedFields(queryTerms: queryTerms, entry: entry),
            )
        }
        .sorted(by: compareRankedResults)

        return rankedResults
            .prefix(limit)
            .map { result in
                SearchDocumentResult(
                    document: result.document,
                    score: result.score,
                    textScore: result.score,
                    vectorScore: 0,
                    matchedFields: result.matchedFields,
                )
            }
    }

    // MARK: Ranking

    private func recencyBoost(for importedAt: Date?,
                              searchedAt: Date,
                              recencyBoostEnabled: Bool) -> Double {
        Self.recencyBoost(
            importedAt: importedAt,
            searchedAt: searchedAt,
            options: options,
            enabled: recencyBoostEnabled,
        )
    }

    private func compareRankedResults(_ lhs: RankedResult, _ rhs: RankedResult) -> Bool {
        if lhs.rankingScore != rhs.rankingScore {
            return lhs.rankingScore > rhs.rankingScore
        }
        if lhs.score != rhs.score {
            return lhs.score > rhs.score
        }
        return (lhs.document.importedAt ?? .distantPast) > (rhs.document.importedAt ?? .distantPast)
    }

    // MARK: BM25

    private func bm25Scores(queryTerms: [String], corpus: PreparedCorpus) -> BM25Scores {
        let uniqueQueryTerms = uniqueTerms(queryTerms)
        guard !uniqueQueryTerms.isEmpty, !corpus.entries.isEmpty else {
            return BM25Scores(scores: [:], topRawScore: 0, scoredEntryIndices: [])
        }

        let k1 = 1.2
        let b = 0.75
        let corpusCount = Double(corpus.count)
        var rawScoresByEntryIndex = [Int: Double]()
        rawScoresByEntryIndex.reserveCapacity(candidateCapacityEstimate(
            queryTerms: uniqueQueryTerms,
            corpus: corpus,
        ))

        for term in uniqueQueryTerms {
            guard let postings = corpus.postingsByTerm[term], !postings.isEmpty else {
                continue
            }
            let df = Double(postings.count)
            let idf = Foundation.log(1 + (corpusCount - df + 0.5) / (df + 0.5))
            for posting in postings {
                let entry = corpus.entries[posting.entryIndex]
                let documentLength = max(Double(entry.bm25Length), 1)
                let frequency = Double(posting.frequency)
                let denominator = frequency + k1 * (1 - b + b * (documentLength / corpus.averageDocumentLength))
                rawScoresByEntryIndex[posting.entryIndex, default: 0] +=
                    idf * ((frequency * (k1 + 1)) / denominator)
            }
        }

        return normalizeScores(rawScoresByEntryIndex, corpus: corpus)
    }

    private func candidateCapacityEstimate(queryTerms: [String], corpus: PreparedCorpus) -> Int {
        var postingCount = 0
        for term in queryTerms {
            postingCount += corpus.postingsByTerm[term]?.count ?? 0
        }
        return min(postingCount, corpus.count)
    }

    private func normalizeScores(_ rawScoresByEntryIndex: [Int: Double],
                                 corpus: PreparedCorpus) -> BM25Scores {
        var scores = [String: BM25Score]()
        scores.reserveCapacity(rawScoresByEntryIndex.count)
        var scoredEntryIndices = [Int]()
        scoredEntryIndices.reserveCapacity(rawScoresByEntryIndex.count)
        var topRawScore = 0.0

        for (entryIndex, rawScore) in rawScoresByEntryIndex {
            guard rawScore > 0 else {
                continue
            }
            let entry = corpus.entries[entryIndex]
            scores[entry.document.id] = BM25Score(
                raw: rawScore,
                normalized: rawScore / (rawScore + options.textScoreSaturationK),
            )
            scoredEntryIndices.append(entryIndex)
            topRawScore = max(topRawScore, rawScore)
        }

        return BM25Scores(
            scores: scores,
            topRawScore: topRawScore,
            scoredEntryIndices: scoredEntryIndices,
        )
    }

    // MARK: Tokenization

    private func preparedEntry(for document: SearchDocument) -> PreparedEntryBuildResult {
        let titleTokens = tokenize(document.title ?? "")
        let descriptionTokens = tokenize(document.description ?? "")
        let categoryTokens = tokenize(document.category ?? "")
        let topicsTokens = tokenize(document.topics.joined(separator: " "))
        let intentTokens = tokenize(document.intent ?? "")
        let memoryTypeTokens = tokenize(document.memoryType ?? "")
        let emotionalWeightTokens = tokenize(document.emotionalWeight ?? "")

        var terms = [String]()
        appendWeightedTerms(titleTokens, weight: 4, to: &terms)
        appendWeightedTerms(descriptionTokens, weight: 2, to: &terms)
        appendWeightedTerms(categoryTokens, weight: 2, to: &terms)
        appendWeightedTerms(topicsTokens, weight: 1, to: &terms)
        appendWeightedTerms(intentTokens, weight: 1, to: &terms)
        appendWeightedTerms(memoryTypeTokens, weight: 1, to: &terms)
        appendWeightedTerms(emotionalWeightTokens, weight: 1, to: &terms)

        var frequencies = [String: Int]()
        frequencies.reserveCapacity(terms.count)
        for term in terms {
            frequencies[term, default: 0] += 1
        }

        let fieldTokens: [String: Set<String>] = [
            "title": Set(titleTokens),
            "description": Set(descriptionTokens),
            "category": Set(categoryTokens),
            "topics": Set(topicsTokens),
            "intent": Set(intentTokens),
            "memoryType": Set(memoryTypeTokens),
            "emotionalWeight": Set(emotionalWeightTokens),
        ]

        return PreparedEntryBuildResult(
            entry: PreparedEntry(
                document: document,
                bm25Length: terms.count,
                fieldTokens: fieldTokens,
            ),
            bm25TermFrequencies: frequencies,
        )
    }

    private func appendWeightedTerms(_ tokens: [String], weight: Int, to terms: inout [String]) {
        guard weight > 0, !tokens.isEmpty else {
            return
        }
        for _ in 0..<weight {
            terms.append(contentsOf: tokens)
        }
    }

    private func queryTerms(for query: String) -> [String] {
        uniqueTerms(tokenize(query))
    }

    private func uniqueTerms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        seen.reserveCapacity(terms.count)
        var unique = [String]()
        unique.reserveCapacity(terms.count)
        for term in terms where seen.insert(term).inserted {
            unique.append(term)
        }
        return unique
    }

    private func matchedFields(queryTerms: [String], entry: PreparedEntry) -> [String] {
        let querySet = Set(queryTerms)
        guard !querySet.isEmpty else {
            return []
        }
        var fields = [String]()
        for fieldName in Self.fieldOrder {
            guard let tokens = entry.fieldTokens[fieldName], !tokens.isEmpty else {
                continue
            }
            if !querySet.isDisjoint(with: tokens) {
                fields.append(fieldName)
            }
        }
        return fields
    }

    private func tokenize(_ value: String) -> [String] {
        SearchTokenizer.tokenize(value)
    }
}
