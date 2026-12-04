public import Foundation
import GRDB
public import IndexingPipelineKit
import os
import SQLiteData

#if DEBUG
private let similarScoreLogger = os.Logger(subsystem: "day.pool.debug", category: "Similar")
#endif

// MARK: - Index

/// The on-device search index for Pool screenshots.
///
/// The index is bound to a single `Embedder` and a single `AssetProvider`
/// at construction. Vectors are keyed by `embedder.corpusSignature`, so
/// switching models requires a new index. The store is a SQLite database
/// under the default Application Support directory, or at an explicit URL.
///
/// ```swift
/// let embedder = Embedder.siglip2Base()
/// try await embedder.loadModels()
/// let index = try Index(embedder: embedder, assetProvider: assetService)
///
/// try await index.add(localIdentifier: phAssetLocalIdentifier)
/// _ = try await index.processPending(budget: .unlimited)
///
/// let hits = try await SearchRequest(query: .text("boarding pass"))
///     .limit(50)
///     .execute(with: index)
/// ```
///
/// SearchEngineKit no longer observes `PHPhotoLibrary` itself, and no longer
/// imports `Photos` at all — callers (in production: the Pool app's
/// `LocalIndexCoordinator`) push `add` and `delete` calls in response to
/// their own change observation and provide image pixels through the
/// `AssetProvider` they pass in.
public actor Index: SimilarSearchIndex, SearchResourceReleasing, SearchIndexStatusSource {

    // MARK: Computed Properties

    public var status: IndexStatus {
        get async throws {
            try await prepare()
            return try await store.currentIndexStatus
        }
    }

    public nonisolated var statusUpdates: AsyncThrowingStream<IndexStatus, any Error> {
        let index = self
        let store = store
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task(priority: .utility) {
                do {
                    try await index.prepare()
                    let updates = await store.indexStatusUpdates()
                    for await status in updates {
                        guard !Task.isCancelled else {
                            break
                        }
                        continuation.yield(status)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public nonisolated var currentStatusSnapshot: IndexStatus {
        store.currentIndexStatusSnapshot
    }

    /// Cumulative count of items embedded by Stage B since the process
    /// started. Reset only on `wipe()`. See `liveEmbeddedCounter`.
    public nonisolated var liveEmbeddedCount: Int {
        liveEmbeddedCounter.withLock { $0 }
    }

    // MARK: Properties

    public nonisolated let corpusSignature: String

    nonisolated let embedder: Embedder

    nonisolated let store: SearchStore

    private nonisolated let categoryIndexer: CategoryIndexer
    private nonisolated let assetProvider: any AssetProvider
    private nonisolated let now: @Sendable () -> Date

    /// Monotonic count of items the pipeline's Stage B has embedded
    /// during this process's lifetime. Persistence (Stage C) may lag
    /// behind because of the unbounded buffer between B and C — this
    /// counter lets Settings show a "processing speed" alongside the
    /// DB-derived "total speed" so the user can see when persistence
    /// is the bottleneck.
    private nonisolated let liveEmbeddedCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

    private var didPrepare = false
    private let preparations = KeyedTaskExecutor<String, Void, any Error>()

    // MARK: Lifecycle

    /// Opens the index at the default location
    /// (`Application Support/SearchEngineKit/SearchEngineKit.sqlite`).
    public init(embedder: Embedder,
                assetProvider: any AssetProvider) throws {
        let directory = try SearchStore.defaultStorageDirectory()
        let url = directory.appendingPathComponent("LocalKit.sqlite")
        try self.init(
            url: url,
            embedder: embedder,
            assetProvider: assetProvider,
        )
    }

    /// Opens the index at an explicit SQLite file URL.
    public init(url: URL,
                embedder: Embedder,
                assetProvider: any AssetProvider,
                now: @escaping @Sendable () -> Date = { Date() }) throws {
        do {
            try SearchStore.prepareStorageDirectory(url.deletingLastPathComponent())
            let database = try DatabasePool(path: url.path)
            try SearchStore.migrate(database)
            self.embedder = embedder
            self.assetProvider = assetProvider
            corpusSignature = embedder.corpusSignature
            self.now = now
            let store = SearchStore(
                database: database,
                corpusSignature: embedder.corpusSignature,
                now: now,
            )
            self.store = store
            categoryIndexer = CategoryIndexer(
                store: store,
                classifier: CategoryClassifier(inferenceScheduler: embedder.inferenceScheduler),
                embedder: embedder,
            )
        } catch {
            throw IndexError.migrationFailed(underlying: error)
        }
    }

    init(embedder: Embedder,
         assetProvider: any AssetProvider,
         store: SearchStore,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.embedder = embedder
        self.assetProvider = assetProvider
        self.store = store
        categoryIndexer = CategoryIndexer(
            store: store,
            classifier: CategoryClassifier(inferenceScheduler: embedder.inferenceScheduler),
            embedder: embedder,
        )
        self.now = now
        corpusSignature = embedder.corpusSignature
    }

    // MARK: Functions

    public func status(forLocalIdentifiers localIdentifiers: Set<String>) async throws -> IndexStatus {
        try await prepare()
        return try await store.indexStatus(forLocalIdentifiers: localIdentifiers)
    }

    public func nextIndexingAttemptAt(forLocalIdentifiers localIdentifiers: Set<String>? = nil) async throws -> Date? {
        try await prepare()
        return try await store.nextIndexingAttemptAt(forLocalIdentifiers: localIdentifiers)
    }

    /// The stored image embeddings of the given assets that are indexed under the current model, in input order. For
    /// on-device consumers only (the DEBUG privacy tripwire); an embedding never leaves the device.
    public func embeddings(forLocalIdentifiers localIdentifiers: [String]) async throws -> [(
        localIdentifier: String,
        embedding: [Float],
    )] {
        try await prepare()
        return try await store.embeddings(forLocalIdentifiers: localIdentifiers)
    }

    public func representativeLocalIdentifiers(from localIdentifiers: [String], limit: Int) async throws -> [String] {
        guard limit > 0 else {
            return []
        }
        let orderedLocalIdentifiers = SearchRepresentativeSelector.orderedUniqueNonEmpty(localIdentifiers)
        guard orderedLocalIdentifiers.count > limit else {
            return orderedLocalIdentifiers
        }

        try await prepare()
        let embeddings = try await store.embeddings(forLocalIdentifiers: orderedLocalIdentifiers)
        var selected = SearchRepresentativeSelector.semanticLocalIdentifiers(from: embeddings, limit: limit)
        guard selected.count < limit else {
            return selected
        }

        let selectedSet = Set(selected)
        selected.append(contentsOf: SearchRepresentativeSelector.positionalLocalIdentifiers(
            from: orderedLocalIdentifiers.filter { !selectedSet.contains($0) },
            limit: limit - selected.count,
        ))
        return selected
    }

    public func findCollectionSimilarResults(for sourceLocalIdentifiers: [String],
                                             excluding excluded: Set<String> = [],
                                             perSourceLimit: Int = 80,
                                             limit: Int = 250) async throws -> [SearchResult] {
        let sources = SearchRepresentativeSelector.orderedUniqueNonEmpty(sourceLocalIdentifiers)
        guard !sources.isEmpty, perSourceLimit > 0, limit > 0 else {
            return []
        }

        try await prepare()

        let sourceExclusions = excluded.union(sources)
        var candidatesByID = [String: CollectionSimilarRanker.CandidateSearchScores]()
        for source in sources {
            try Task.checkCancellation()
            let results = try await executeSimilarQuery(
                sourceLocalIdentifier: source,
                limit: perSourceLimit,
                excludedLocalIdentifiers: sourceExclusions,
                absoluteMinimumScore: CollectionSimilarRanker.candidateAbsoluteMinimumScore,
                relativeToBestScore: CollectionSimilarRanker.candidateRelativeToBestScore,
                usesNearestFallback: false,
                logKind: "collectionSource",
            )
            for (rank, result) in results.enumerated() where !sourceExclusions.contains(result.id) {
                let rankContribution = CollectionSimilarRanker.rankContribution(forRank: rank)
                if var candidate = candidatesByID[result.id] {
                    candidate.reciprocalRankScore += rankContribution
                    candidate.sourceHitCount += 1
                    candidatesByID[result.id] = candidate
                } else {
                    candidatesByID[result.id] = CollectionSimilarRanker.CandidateSearchScores(
                        reciprocalRankScore: rankContribution,
                        sourceHitCount: 1,
                    )
                }
            }
        }
        guard !candidatesByID.isEmpty else {
            return []
        }

        let sourceEmbeddingRows = try await store.embeddings(forLocalIdentifiers: sources)
        let sourceEmbeddings = sourceEmbeddingRows.map(\.embedding)
        guard !sourceEmbeddings.isEmpty else {
            return []
        }

        let candidateEmbeddings = try await store.embeddings(forLocalIdentifiers: Array(candidatesByID.keys))
        return CollectionSimilarRanker.rankedResults(
            candidateEmbeddings: candidateEmbeddings,
            candidatesByID: candidatesByID,
            sourceEmbeddings: sourceEmbeddings,
            limit: limit,
        )
    }

    public func add(localIdentifier: String) async throws {
        try await add(localIdentifiers: [localIdentifier])
    }

    public func add(localIdentifiers: [String]) async throws {
        guard !localIdentifiers.isEmpty else {
            return
        }
        try await prepare()
        let infos = await assetProvider.assets(for: localIdentifiers)
        let stats = try await store.upsertSnapshots(infos)
        logSnapshotUpsert(stats, source: "change")
    }

    public func delete(localIdentifier: String) async throws {
        try await delete(localIdentifiers: [localIdentifier])
    }

    public func delete(localIdentifiers: Set<String>) async throws {
        guard !localIdentifiers.isEmpty else {
            return
        }
        try await prepare()
        try await store.removeAssets(localIdentifiers: localIdentifiers)
    }

    /// Replaces the known asset set with the given local identifiers. Anything
    /// in the index but not in `localIdentifiers` is deleted. Anything in
    /// `localIdentifiers` but not yet in the index is enqueued for embedding.
    ///
    /// This is the bulk equivalent of "SearchEngineKit, here's everything I have
    /// right now" and is what an app-side `LocalIndexCoordinator` calls when
    /// it sees a `PHPhotoLibraryChange` or a fresh enumeration on launch.
    ///
    /// The upsert and the cascading delete run in two separate transactions.
    /// If the call is interrupted between them, you can transiently observe
    /// an asset as both indexed *and* removed; the next `setLibrary` call
    /// reconciles. Acceptable for our use because callers invoke this in
    /// response to a single PHPhotoLibraryChange or initial enumeration.
    public func setLibrary(_ localIdentifiers: Set<String>) async throws {
        try await prepare()
        let infos = await assetProvider.assets(for: Array(localIdentifiers))
        var stats = try await store.upsertSnapshots(infos)
        let removal: AssetRemoval
        do {
            removal = try await store.removeAssets(notIn: localIdentifiers)
        } catch {
            logSnapshotUpsert(stats, source: "library")
            throw error
        }
        stats.recordRemoval(removal, fileSizes: await store.storageFileSizes())
        logSnapshotUpsert(stats, source: "library")
    }

    /// Loads the text encoder and tokenizer and runs a throwaway prediction
    /// before the first text query, so it doesn't pay the Neural Engine
    /// specialization cost. The embedder shares an in-flight model load, so
    /// callers can safely invoke this while indexing or search is already
    /// preparing text search.
    public func preloadTextSearchModel() async throws {
        try await embedder.prewarmTextModel()
    }

    /// Loads the image model. With `waitForNeuralEngine`, also waits for the Neural Engine compile when the load was
    /// served by a GPU stand-in, so a warm-up pays that compile before it lets the model go.
    @discardableResult
    public func preloadImageIndexingModel(computeMode: IndexingComputeMode? = nil,
                                          waitForNeuralEngine: Bool = false) async throws -> Int {
        let batchSize = try await embedder.prepareForImageIndexing(mode: computeMode)
        if waitForNeuralEngine {
            await embedder.waitForNeuralEngineUpgrade()
        }
        return batchSize
    }

    /// Drains the pending queue and embeds new assets. Returns the index
    /// status at the end of the run.
    ///
    /// Early-outs without loading the image CoreML model when the queue
    /// is already empty — avoids paying ~185 MB of Espresso runtime memory
    /// for a no-op run on app foreground when the library is fully indexed.
    /// If the model happens to be loaded from a prior run, it's also
    /// unloaded here so foreground sessions return to a slim baseline.
    ///
    /// If the queue is empty when the call returns, the image CoreML model
    /// is automatically unloaded to free memory. The text model stays loaded
    /// for query latency.
    @discardableResult
    public func processPending(budget: IndexingBudget) async throws -> IndexStatus {
        try await processPending(budget: budget, localIdentifiers: nil, computeMode: nil)
    }

    @discardableResult
    public func processPending(budget: IndexingBudget,
                               computeMode: IndexingComputeMode) async throws -> IndexStatus {
        try await processPending(budget: budget, localIdentifiers: nil, computeMode: computeMode)
    }

    @discardableResult
    public func processPending(localIdentifiers: Set<String>,
                               budget: IndexingBudget) async throws -> IndexStatus {
        try await processPending(budget: budget, localIdentifiers: localIdentifiers, computeMode: nil)
    }

    @discardableResult
    public func processPending(localIdentifiers: Set<String>,
                               budget: IndexingBudget,
                               computeMode: IndexingComputeMode) async throws -> IndexStatus {
        try await processPending(budget: budget, localIdentifiers: localIdentifiers, computeMode: computeMode)
    }

    /// Erases every row from every SearchEngineKit table and clears in-memory
    /// caches. Leaves CoreML models loaded so a follow-up `processPending`
    /// doesn't pay the model-reload cost. Callers that want to free model
    /// memory (e.g. sign-out) should call `embedder.unloadImageModel()` /
    /// `embedder.unloadTextModel()` explicitly after `wipe()`.
    public func wipe() async throws {
        try await prepare()
        try await store.wipeAll()
        liveEmbeddedCounter.withLock { $0 = 0 }
        didPrepare = false
    }

    #if DEBUG
    /// `-PoolDebugMemoryProbe`: what the index's in-memory caches hold, measured by dropping and rebuilding them.
    public func memoryProbe() async throws -> String {
        try await prepare()
        return try await store.memoryProbe()
    }
    #endif

    public func releaseTextSearchResources() async {
        await embedder.unloadTextModel()
    }

    /// Labels indexed photos into categories for automatic albums, running a
    /// decoupled pass over stored embeddings. Pass the installed classifier
    /// asset version so a head bump re-labels everything. Missing or unusable
    /// resources throw so the caller can expose recovery UI.
    public func classifyPendingCategories(modelVersion: Int) async throws {
        try await prepare()
        try await categoryIndexer.classifyPending(modelVersion: modelVersion)
    }

    /// Confident category groups for automatic albums: each gated class label
    /// with its member photos, newest first. Empty until photos have been
    /// classified.
    public func categoryAlbums(options: CategoryGroupingOptions = .default) async throws -> [CategoryGroup] {
        try await prepare()
        return try await store.enrichedCategoryGroups(options: options)
    }

    public func execute(_ request: SearchRequest) async throws -> [SearchResult] {
        try await prepare()
        guard !request.query.isEmpty else {
            return []
        }
        let requestedLimit = request.limit ?? SearchRequest.defaultLimit
        guard requestedLimit > 0 else {
            return []
        }
        let excludedLocalIdentifiers = request.excludedLocalIdentifiers ?? []
        let allowedLocalIdentifiers = request.allowedLocalIdentifiers

        switch request.query {
        case .text(let text):
            guard let normalized = SearchRequest.normalizedTextQuery(text) else {
                return []
            }
            if await !embedder.isTextModelLoaded {
                try await embedder.loadTextModel()
            }
            return try await executeTextQuery(
                normalized,
                limit: requestedLimit,
                excludedLocalIdentifiers: excludedLocalIdentifiers,
                allowedLocalIdentifiers: allowedLocalIdentifiers,
            )

        case .similar(let sourceLocalIdentifier):
            return try await executeSimilarQuery(
                sourceLocalIdentifier: sourceLocalIdentifier,
                limit: requestedLimit,
                excludedLocalIdentifiers: excludedLocalIdentifiers,
                allowedLocalIdentifiers: allowedLocalIdentifiers,
            )
        }
    }

    /// Embeds the given assets now, beside any pass already running, for a photo opened before the backlog reached
    /// it. Assets another pass holds are left to it. The image model stays loaded for the backlog.
    @discardableResult
    public func processOnDemand(localIdentifiers: Set<String>) async throws -> IndexStatus {
        try await processPending(
            budget: .maximumAssetCount(localIdentifiers.count),
            localIdentifiers: localIdentifiers,
            computeMode: nil,
            unloadsImageModelWhenDone: false,
        )
    }

    #if DEBUG
    /// The source's nearest neighbours with their cosine scores, before any floor, plus the floors Similar applies;
    /// nil when the source has no embedding. For the DEBUG Similar probe, which logs scores only.
    public func similarScoreProfile(for sourceLocalIdentifier: String, limit: Int) async throws
        -> (candidates: [(id: String, score: Float)], absoluteFloor: Float, relativeToBest: Float)? {
        try await prepare()
        guard let queryEmbedding = try await store.embedding(forLocalIdentifier: sourceLocalIdentifier) else {
            return nil
        }
        let snapshot = await store.vectorSearchSnapshot()
        let candidates = try snapshot.search(
            queryEmbedding: queryEmbedding,
            topK: limit,
            excluding: [sourceLocalIdentifier],
        )
        return (candidates, Self.similarAbsoluteMinimumScore, Self.similarRelativeToBestScore)
    }
    #endif

    func prepare() async throws {
        guard !didPrepare else {
            return
        }
        let store = store
        try await preparations.run(for: "prepare-store", priority: .utility) {
            try await store.prepare()
        }
        didPrepare = true
    }

    /// Lease cleanup must outlive cancellation of the indexing task. GRDB's
    /// async writer checks the caller's cancellation state before entering the
    /// transaction, so running this write directly from the cancelled task can
    /// leave rows stuck in `.processing` until their leases expire.
    nonisolated func releaseLeases(owner: IndexingQueue.Owner) async {
        let cleanupTask = Task(priority: .utility) { [store] in
            try await store.releaseLeases(owner: owner)
        }
        do {
            try await cleanupTask.value
        } catch {
            log.error("Index: failed to release indexing leases", context: [
                "error": error.localizedDescription
            ])
        }
    }

    private func logSnapshotUpsert(_ stats: SnapshotUpsertStats, source: String) {
        guard stats.hasWrites else {
            return
        }
        // Under the every-photo processing, or while rows from an earlier such launch may remain, the counts include
        // photos that are not Pool media, and a host's logs may leave the device: they would tell how many photos the
        // phone holds. Checked in every build.
        if EngineLog.leavesCountsOut {
            log.info("Index: snapshot upsert (counts left out while the index may hold photos)")
            return
        }
        let message = stats.logMessage(source: source)
        if stats.isBulkRewrite {
            log.warning(message)
        } else {
            log.info(message)
        }
    }

    @discardableResult
    private func processPending(budget: IndexingBudget,
                                localIdentifiers: Set<String>?,
                                computeMode: IndexingComputeMode?,
                                unloadsImageModelWhenDone: Bool = true) async throws -> IndexStatus {
        try await prepare()

        let initialStatus: IndexStatus =
            if let localIdentifiers {
                try await store.indexStatus(forLocalIdentifiers: localIdentifiers)
            } else {
                try await store.currentIndexStatus
            }
        if initialStatus.queuedCount == 0 {
            if unloadsImageModelWhenDone, await embedder.isImageModelLoaded {
                await embedder.unloadImageModel()
            }
            return initialStatus
        }

        let owner = IndexingQueue.makeOwner(context: .background)
        let pipeline = IndexingPipeline(
            embedder: embedder,
            assetProvider: assetProvider,
            store: store,
            corpusSignature: corpusSignature,
            targetImageSize: CGSize(width: embedder.imageSize, height: embedder.imageSize),
            leaseExpiration: { [now] in now().addingTimeInterval(IndexingQueue.assetLeaseDuration) },
            maximumAssetCount: budget.maximumAssetCount,
            allowedLocalIdentifiers: localIdentifiers,
            computeMode: computeMode,
            liveEmbeddedCounter: liveEmbeddedCounter,
        )

        do {
            _ = try await pipeline.run(owner: owner)
        } catch is CancellationError {
            await releaseLeases(owner: owner)
            throw CancellationError()
        } catch {
            await releaseLeases(owner: owner)
            throw error
        }

        let status: IndexStatus =
            if let localIdentifiers {
                try await store.indexStatus(forLocalIdentifiers: localIdentifiers)
            } else {
                try await store.currentIndexStatus
            }
        if unloadsImageModelWhenDone, status.queuedCount == 0 {
            await embedder.unloadImageModel()
        }
        return status
    }

    private func executeTextQuery(_ text: String,
                                  limit: Int,
                                  excludedLocalIdentifiers: Set<String>,
                                  allowedLocalIdentifiers: Set<String>?) async throws -> [SearchResult] {
        let queryEmbedding = try await textQueryEmbedding(for: text)
        if let allowedLocalIdentifiers {
            return try await scopedTextResults(
                queryEmbedding: queryEmbedding,
                allowedLocalIdentifiers: allowedLocalIdentifiers,
                excludedLocalIdentifiers: excludedLocalIdentifiers,
                limit: limit,
            )
        }
        let candidateCount = max(
            limit * Self.textCandidateMultiplier,
            Self.textMinimumCandidateCount,
        )
        let snapshot = await store.vectorSearchSnapshot()
        let raw = try snapshot.search(queryEmbedding: queryEmbedding, topK: candidateCount)
        // Vector search always returns the top-K nearest neighbors, even when
        // none are real matches. Drop candidates below the cosine floor so a
        // query with no relevant screenshot returns nothing instead of the
        // least-bad noise.
        let filtered = raw.filter { $0.score >= Self.textAbsoluteMinimumScore }
        return try await results(for: filtered, excludedLocalIdentifiers: excludedLocalIdentifiers, limit: limit)
    }

    /// Scoped queries score the allowed identifiers directly instead of intersecting a global
    /// top-K, so a match inside the scope can never be starved out by better global results.
    private func scopedTextResults(queryEmbedding: [Float],
                                   allowedLocalIdentifiers: Set<String>,
                                   excludedLocalIdentifiers: Set<String>,
                                   limit: Int) async throws -> [SearchResult] {
        let scored = try await scopedScoredCandidates(
            queryEmbedding: queryEmbedding,
            allowedLocalIdentifiers: allowedLocalIdentifiers,
        ).filter { $0.score >= Self.textAbsoluteMinimumScore }
        return try await results(for: scored, excludedLocalIdentifiers: excludedLocalIdentifiers, limit: limit)
    }

    private func scopedScoredCandidates(queryEmbedding: [Float],
                                        allowedLocalIdentifiers: Set<String>) async throws
        -> [(id: String, score: Float)] {
        let embeddings = try await store.embeddings(forLocalIdentifiers: Array(allowedLocalIdentifiers))
        return embeddings
            .map { (id: $0.localIdentifier, score: VectorCodec.dot(queryEmbedding, $0.embedding)) }
            .sorted { $0.score > $1.score }
    }

    private func executeSimilarQuery(sourceLocalIdentifier: String,
                                     limit: Int,
                                     excludedLocalIdentifiers: Set<String>,
                                     allowedLocalIdentifiers: Set<String>? = nil,
                                     absoluteMinimumScore: Float = Index.similarAbsoluteMinimumScore,
                                     relativeToBestScore: Float = Index.similarRelativeToBestScore,
                                     usesNearestFallback: Bool = true,
                                     logKind: String = "tile") async throws -> [SearchResult] {
        let policy = usesNearestFallback && absoluteMinimumScore == SimilarScorePolicy.standard.absoluteFloor
            ? SimilarScorePolicy.standard
            : SimilarScorePolicy(absoluteFloor: absoluteMinimumScore, relativeToBest: relativeToBestScore)
        guard let queryEmbedding = try await store.embedding(forLocalIdentifier: sourceLocalIdentifier) else {
            return []
        }
        var excluded = excludedLocalIdentifiers
        excluded.insert(sourceLocalIdentifier)
        if let allowedLocalIdentifiers {
            return try await scopedSimilarResults(
                queryEmbedding: queryEmbedding,
                allowedLocalIdentifiers: allowedLocalIdentifiers,
                excluded: excluded,
                limit: limit,
                policy: policy,
                logContext: ["kind": logKind],
            )
        }
        return try await similarResults(
            queryEmbedding: queryEmbedding,
            excluded: excluded,
            limit: limit,
            policy: policy,
            logContext: ["kind": logKind],
        )
    }

    private func scopedSimilarResults(queryEmbedding: [Float],
                                      allowedLocalIdentifiers: Set<String>,
                                      excluded: Set<String>,
                                      limit: Int,
                                      policy: SimilarScorePolicy,
                                      logContext: [String: String]) async throws -> [SearchResult] {
        let candidates = try await scopedScoredCandidates(
            queryEmbedding: queryEmbedding,
            allowedLocalIdentifiers: allowedLocalIdentifiers,
        ).filter { !excluded.contains($0.id) }
        return try await thresholdedSimilarResults(
            from: candidates,
            excluded: excluded,
            limit: limit,
            policy: policy,
            logContext: logContext,
        )
    }

    private func similarResults(queryEmbedding: [Float],
                                excluded: Set<String>,
                                limit: Int,
                                policy: SimilarScorePolicy,
                                logContext: [String: String]) async throws -> [SearchResult] {
        let snapshot = await store.vectorSearchSnapshot()
        let candidates = try snapshot.search(queryEmbedding: queryEmbedding, topK: limit, excluding: excluded)
        return try await thresholdedSimilarResults(
            from: candidates,
            excluded: excluded,
            limit: limit,
            policy: policy,
            logContext: logContext,
        )
    }

    private func thresholdedSimilarResults(from candidates: [(id: String, score: Float)],
                                           excluded: Set<String>,
                                           limit: Int,
                                           policy: SimilarScorePolicy,
                                           logContext: [String: String]) async throws -> [SearchResult] {
        guard let bestScore = candidates.first?.score else {
            return []
        }
        // Log the distribution so the score floors can be tuned from real data.
        var context = logContext
        context.merge([
            "excludedCount": EngineLog.loggableCount(excluded.count),
            "candidateCount": EngineLog.loggableCount(candidates.count),
            "bestScore": String(format: "%.3f", bestScore),
            "topScores": candidates.prefix(8).map { String(format: "%.3f", $0.score) }.joined(separator: ","),
        ]) { current, _ in current }
        log.debug("Index: similar lookup", context: context)
        let shown = policy.select(candidates, score: \.score, limit: limit)
        #if DEBUG
        // Scores and counts only, never an identifier: tuning the floors for camera photos reads these from the log.
        let topScores = context["topScores"] ?? ""
        let bestScoreText = context["bestScore"] ?? ""
        let passAbsolute = candidates.count { $0.score >= policy.absoluteFloor }
        let passRelative = candidates.count { $0.score >= bestScore * policy.relativeToBest }
        let usedFallback = bestScore < policy.absoluteFloor && !shown.isEmpty
        similarScoreLogger.notice(
            "Similar best=\(bestScoreText, privacy: .public) top=\(topScores, privacy: .public) candidates=\(candidates.count, privacy: .public) passAbs=\(passAbsolute, privacy: .public) passRel=\(passRelative, privacy: .public) shown=\(shown.count, privacy: .public) nearestFallback=\(usedFallback, privacy: .public)"
        )
        #endif
        let filtered = shown
        return try await results(for: filtered, excludedLocalIdentifiers: excluded, limit: limit)
    }

    private func textQueryEmbedding(for text: String) async throws -> [Float] {
        let embeddings = try await embedder.embed(
            text: text,
            "a photo of \(text)",
            "a picture of \(text)",
        )
        let dimension = embeddings.first?.count ?? 0
        guard dimension > 0 else {
            throw SearchError.embeddingUnavailable
        }
        var average = [Float](repeating: 0, count: dimension)
        var validCount = 0
        for embedding in embeddings where embedding.count == dimension {
            validCount += 1
            for i in 0..<dimension {
                average[i] += embedding[i]
            }
        }
        guard validCount > 0 else {
            throw SearchError.embeddingUnavailable
        }
        let divisor = Float(validCount)
        for i in average.indices {
            average[i] /= divisor
        }
        return VectorCodec.normalized(average)
    }

    private func results(for scored: [(id: String, score: Float)],
                         excludedLocalIdentifiers: Set<String>,
                         limit: Int) async throws -> [SearchResult] {
        let ids = scored.map(\.id)
        let records = try await store.records(for: ids)
        var out = [SearchResult]()
        out.reserveCapacity(min(limit, scored.count))
        for entry in scored {
            guard records[entry.id] != nil else {
                continue
            }
            if excludedLocalIdentifiers.contains(entry.id) {
                continue
            }
            out.append(SearchResult(id: entry.id, score: entry.score))
            if out.count >= limit {
                break
            }
        }
        return out
    }
}

// MARK: - SearchRequest helper

extension SearchRequest {
    static func normalizedTextQuery(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Index text-search tuning

extension Index {
    /// Multiplier applied to the requested `limit` when claiming candidates
    /// from the vector matrix. We oversample so the post-filter steps
    /// (corpus signature mismatch, caller exclusions) still leave enough
    /// results to honor the limit.
    fileprivate static let textCandidateMultiplier = 4

    /// Lower bound on the number of candidates considered for text search,
    /// regardless of the caller's `limit`.
    fileprivate static let textMinimumCandidateCount = 120

    /// Hard floor on a candidate's cosine score for text queries. At or below
    /// this the neighbor is noise rather than a match, so it is dropped before
    /// building results.
    fileprivate static let textAbsoluteMinimumScore: Float = 0

    fileprivate static let similarAbsoluteMinimumScore: Float = 0.8

    fileprivate static let similarRelativeToBestScore: Float = 0.83
}
