import Foundation
import GRDB
import IndexingPipelineKit
import os
import SQLiteData

#if DEBUG
private let searchStoreLogger = os.Logger(subsystem: "day.pool.debug", category: "LocalIndex")
#endif

// MARK: - SearchStore

actor SearchStore {

    // MARK: Static Properties

    /// Cooldown before a `.failed` asset is auto-retried, provided the
    /// asset's `modificationDate` has advanced since the failure.
    static let failureRetryCooldown: TimeInterval = 6 * 60 * 60

    /// Hard ceiling: failed assets are retried weekly regardless of
    /// modification — escape hatch for transient missing-resources errors.
    static let failureWeeklyRetryInterval: TimeInterval = 7 * 24 * 60 * 60

    private static let snapshotUpsertBatchSize = 90
    private static let deleteBatchSize = 1000

    // MARK: Computed Properties

    var currentIndexStatus: IndexStatus {
        get async throws {
            guard didLoadCaches else {
                let status = try await database.read { db in
                    try IndexStatusRequest(corpusSignature: corpusSignature).fetch(db)
                }
                updateIndexStatusSnapshot(status)
                return status
            }
            if cachedIndexStatusNeedsRefresh {
                refreshCachedIndexStatus(at: now())
            }
            return cachedIndexStatus
        }
    }

    nonisolated var currentIndexStatusSnapshot: IndexStatus {
        indexStatusSnapshot.withLock { $0 }
    }

    // MARK: Properties

    let database: any DatabaseWriter
    let corpusSignature: String

    private nonisolated let indexStatusSnapshot = OSAllocatedUnfairLock<IndexStatus>(initialState: .idle)
    private let now: @Sendable () -> Date
    private var didLoadCaches = false
    private var assetCache = [String: SearchAssetRow]()
    private var assetIDsByPriority = [String]()
    private var nextClaimPriorityIndex = 0
    private var idsByLocalIdentifier = [String: String]()
    private var indexStateCache = [String: SearchAssetIndexStateRow]()
    private var cachedIndexStatus = IndexStatus.idle
    private var cachedProcessingCount = 0
    private var cachedIndexStatusNeedsRefresh = false
    private var embeddingSignatures = [String: String]()
    private var vectorCache = VectorMatrixCache()
    private var statusContinuations = [UUID: AsyncStream<IndexStatus>.Continuation]()
    private var categoryContinuations = [UUID: AsyncStream<Void>.Continuation]()

    // MARK: Lifecycle

    init(database: any DatabaseWriter,
         corpusSignature: String = SigLIP2BasePatch16_224EmbeddingModel.modelCorpusSignature,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.corpusSignature = corpusSignature
        self.now = now
        // Synchronous on purpose: `currentIndexStatusSnapshot` must be correct
        // the moment a store exists — the readiness provider reads it in its
        // own init to gate search availability, and a transiently idle
        // snapshot would misreport readiness at launch. This read showed up in
        // a captured 159ms main-thread stall, but the stall's real cause is
        // that launch constructs `Index` (migration probe included) on the
        // main thread; fixing that belongs at the construction site, not by
        // weakening this contract.
        if let status = try? Self.readCurrentIndexStatusSnapshotSync(database: database, corpusSignature: corpusSignature) {
            cachedIndexStatus = status
            updateIndexStatusSnapshot(status)
        }
    }

    // MARK: Static Functions

    static func makeDefaultDatabase(storageDirectory: URL? = nil) throws -> any DatabaseWriter {
        let directory = try storageDirectory ?? defaultStorageDirectory()
        try prepareStorageDirectory(directory)
        return try DatabasePool(path: directory.appendingPathComponent("LocalKit.sqlite").path)
    }

    /// Creates the index's directory and keeps it out of device backups, at creation and on every open. The index holds
    /// photo identifiers and embeddings of photos that never leave the phone; an iCloud or computer backup would carry
    /// them off it. The index is rebuilt from the library, so a restored device loses nothing.
    static func prepareStorageDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    static func defaultStorageDirectory() throws -> URL {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true,
        )
        // The on-disk name predates the module rename; changing it would abandon every installed index.
        return applicationSupport.appendingPathComponent("LocalKit", isDirectory: true)
    }

    static func migrate(_ database: any DatabaseWriter) throws {
        let migrator = makeMigrator()
        try migrator.migrate(database)
    }

    /// Runs `migrate` only when the chain is incomplete.
    ///
    /// `prepare()` migrates so a directly-constructed store (tests) works on a
    /// fresh database, but the production store arrives via `Index.init`, which
    /// has already migrated — and in DEBUG every `migrate` call replays the
    /// whole chain into a temp database for the schema-change probe. Skipping
    /// the duplicate keeps launch from paying that twice; the first call still
    /// carries the full probe, so the developer auto-wipe safety net stands.
    static func migrateIfNeeded(_ database: any DatabaseWriter) async throws {
        let isMigrated = try await database.read { db in
            try makeMigrator().hasCompletedMigrations(db)
        }
        guard !isMigrated else {
            return
        }
        try migrate(database)
    }

    private static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        #if DEBUG
        // Opt-in via POOL_SCHEMA_PROBE=1 — see AppDatabaseBootstrap for why the
        // probe no longer runs on every DEBUG launch.
        if ProcessInfo.processInfo.environment["POOL_SCHEMA_PROBE"] != nil {
            migrator.eraseDatabaseOnSchemaChange = true
        }
        #endif
        SearchMigrator.registerMigrations(on: &migrator)
        return migrator
    }

    /// Dates roundtrip through SQLite with millisecond precision, but
    /// PHAsset hands back microsecond precision. A strict `!=` comparison
    /// would treat 1733752027.738 (from DB) and 1733752027.738161 (from
    /// PHAsset) as different — and that triggered a full re-embed of
    /// every screenshot on every cold launch. Tolerate sub-second drift.
    private static func datesAreEffectivelyEqual(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case (nil, _), (_, nil): false
        case (let l?, let r?): abs(l.timeIntervalSince(r)) < 1.0
        }
    }

    private static func readCurrentIndexStatusSnapshotSync(database: any DatabaseReader,
                                                           corpusSignature: String) throws -> IndexStatus {
        try database.read { db in
            try IndexStatusRequest(corpusSignature: corpusSignature).fetch(db)
        }
    }

    private static func planSnapshotUpsert(info: AssetInfo,
                                           existing: SearchAssetRow?,
                                           existingIndexState: SearchAssetIndexStateRow?,
                                           corpusSignature: String,
                                           now: Date) -> SnapshotUpsertPlan {
        let id = info.id
        let metadataChanged =
            existing?.pixelWidth != info.pixelWidth
                || existing?.pixelHeight != info.pixelHeight
                || !datesAreEffectivelyEqual(existing?.creationDate, info.creationDate)
                || !datesAreEffectivelyEqual(existing?.modificationDate, info.modificationDate)
        let shouldResetIndex =
            existing == nil
                || existingIndexState == nil
                || metadataChanged
                || existing?.corpusSignature != corpusSignature
                || existingIndexState?.corpusSignature != corpusSignature
        let nextState = shouldResetIndex ? .pending : existingIndexState?.state ?? .pending
        let nextFailureReason = shouldResetIndex ? nil : existingIndexState?.failureReason
        let asset = SearchAssetRow(
            id: id,
            localIdentifier: info.id,
            pixelWidth: info.pixelWidth,
            pixelHeight: info.pixelHeight,
            creationDate: info.creationDate,
            modificationDate: info.modificationDate,
            indexedAt: shouldResetIndex ? nil : existing?.indexedAt,
            corpusSignature: shouldResetIndex ? corpusSignature : existing?.corpusSignature ?? corpusSignature,
            failureReason: nil,
        )
        let indexState = SearchAssetIndexStateRow(
            id: id,
            localIdentifier: info.id,
            state: nextState,
            corpusSignature: corpusSignature,
            failureReason: nextFailureReason,
            leaseOwner: shouldResetIndex ? nil : existingIndexState?.leaseOwner,
            leaseExpiresAt: shouldResetIndex ? nil : existingIndexState?.leaseExpiresAt,
            attemptCount: shouldResetIndex ? 0 : existingIndexState?.attemptCount ?? 0,
            nextAttemptAt: shouldResetIndex ? nil : existingIndexState?.nextAttemptAt,
            updatedAt: shouldResetIndex ? now : existingIndexState?.updatedAt ?? now,
        )
        let isUnchanged =
            !shouldResetIndex
                && existing?.localIdentifier == info.id
                && existingIndexState?.state == nextState
                && existingIndexState?.failureReason == nextFailureReason
                && existingIndexState?.corpusSignature == corpusSignature
                && existingIndexState?.leaseOwner == indexState.leaseOwner
                && existingIndexState?.leaseExpiresAt == indexState.leaseExpiresAt
                && existingIndexState?.attemptCount == indexState.attemptCount
                && existingIndexState?.nextAttemptAt == indexState.nextAttemptAt

        return SnapshotUpsertPlan(
            asset: asset,
            indexState: indexState,
            shouldResetIndex: shouldResetIndex,
            isUnchanged: isUnchanged,
        )
    }

    private static func isClaimableForIndexing(id _: String,
                                               indexState: SearchAssetIndexStateRow?,
                                               at date: Date,
                                               corpusSignature: String,
                                               hasCurrentArtifacts: Bool) -> Bool {
        guard let indexState else {
            return true
        }
        guard indexState.corpusSignature == corpusSignature else {
            return true
        }
        if let nextAttemptAt = indexState.nextAttemptAt, nextAttemptAt > date {
            return false
        }

        switch indexState.state {
        case .pending:
            return !hasCurrentArtifacts

        case .processing:
            guard !hasCurrentArtifacts else {
                return false
            }
            return (indexState.leaseExpiresAt ?? .distantPast) <= date

        case .ready:
            return !hasCurrentArtifacts

        case .failed:
            return false
        }
    }

    private static func fileSize(atPath path: String) -> Int64? {
        guard !path.isEmpty, path != ":memory:",
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    // MARK: Functions

    func storageFileSizes() -> StorageFileSizes {
        StorageFileSizes(
            databaseBytes: Self.fileSize(atPath: database.path),
            walBytes: Self.fileSize(atPath: database.path + "-wal"),
        )
    }

    func indexStatus(forLocalIdentifiers localIdentifiers: Set<String>) async throws -> IndexStatus {
        if !didLoadCaches {
            try await rebuildSearchCaches()
        }
        guard !localIdentifiers.isEmpty else {
            return IndexStatus(queuedCount: 0, indexedCount: 0, failedCount: 0, isProcessing: false)
        }

        var pendingCount = 0
        var processingCount = 0
        var indexedCount = 0
        var failedCount = 0
        var lastUpdatedAt = Date.distantPast
        for localIdentifier in localIdentifiers {
            guard let id = idsByLocalIdentifier[localIdentifier] else {
                // AssetProvider explicitly omits identifiers that no longer
                // resolve. Treat them as completed failures for this snapshot;
                // there is no store row the indexing queue could ever claim.
                failedCount += 1
                continue
            }
            guard let state = indexStateCache[id],
                  state.corpusSignature == corpusSignature else {
                pendingCount += 1
                continue
            }

            switch state.state {
            case .pending: pendingCount += 1
            case .processing: processingCount += 1
            case .ready: indexedCount += 1
            case .failed: failedCount += 1
            }
            if state.updatedAt > lastUpdatedAt {
                lastUpdatedAt = state.updatedAt
            }
        }
        return IndexStatus(
            queuedCount: pendingCount + processingCount,
            indexedCount: indexedCount,
            failedCount: failedCount,
            isProcessing: processingCount > 0,
            lastUpdatedAt: lastUpdatedAt,
        )
    }

    /// Returns when the next queued asset can be claimed. An immediate date
    /// means at least one pending asset is claimable now; a future date means
    /// every queued asset is still protected by an active lease or retry gate.
    func nextIndexingAttemptAt(forLocalIdentifiers localIdentifiers: Set<String>? = nil) async throws -> Date? {
        if !didLoadCaches {
            try await rebuildSearchCaches()
        }

        let currentDate = now()
        let signature = corpusSignature
        var earliestFutureDate: Date?

        for id in assetIDsByPriority {
            guard let asset = assetCache[id],
                  localIdentifiers?.contains(asset.localIdentifier) ?? true else {
                continue
            }

            let state = indexStateCache[id]
            let hasCurrentArtifacts = asset.indexedAt != nil
                && asset.corpusSignature == signature
                && embeddingSignatures[id] == signature
            if Self.isClaimableForIndexing(
                id: id,
                indexState: state,
                at: currentDate,
                corpusSignature: signature,
                hasCurrentArtifacts: hasCurrentArtifacts,
            ) {
                return currentDate
            }

            guard let state,
                  state.corpusSignature == signature,
                  !hasCurrentArtifacts,
                  state.state == .pending || state.state == .processing else {
                continue
            }

            var retryAt = currentDate
            if let nextAttemptAt = state.nextAttemptAt, nextAttemptAt > retryAt {
                retryAt = nextAttemptAt
            }
            if state.state == .processing,
               let leaseExpiresAt = state.leaseExpiresAt,
               leaseExpiresAt > retryAt {
                retryAt = leaseExpiresAt
            }
            guard retryAt > currentDate else {
                continue
            }
            earliestFutureDate = min(earliestFutureDate ?? retryAt, retryAt)
        }

        return earliestFutureDate
    }

    /// Loads the in-memory caches from SQLite and reconciles any rows left
    /// in a transient state from a previous run.
    ///
    /// - `rebuildSearchCaches()` reads `poolLocalSearchAssets`,
    ///   `poolLocalSearchAssetIndexStates`, and `poolLocalSearchEmbeddings`
    ///   in a single `database.read` transaction and populates every cache
    ///   used by subsequent queries.
    /// - `recoverInterruptedIndexStates()` then computes repair decisions
    ///   purely from those in-memory caches — no additional database read —
    ///   and writes them in one `database.write` transaction. Since
    ///   `SearchStore` is an actor and `prepare()` only runs at construction,
    ///   no other writer can interleave between the two steps.
    ///
    func prepare() async throws {
        try await Self.migrateIfNeeded(database)
        #if DEBUG
        // Both deltas are the whole process's: launch work running beside the load lands in them too. The caches'
        // own size is what `-PoolDebugMemoryProbe` reports as dropped -> rebuilt.
        let footprintBefore = ProcessMemorySnapshot.current().footprintBytes ?? 0
        let mallocBefore = ProcessMemorySnapshot.mallocBytesInUse()
        let startedAt = ContinuousClock.now
        #endif
        try await rebuildSearchCaches()
        #if DEBUG
        let footprintAfter = ProcessMemorySnapshot.current().footprintBytes ?? 0
        let mallocAfter = ProcessMemorySnapshot.mallocBytesInUse()
        let vectorMB = vectorCache.vectorByteCount / 1_048_576
        let milliseconds = Int(startedAt.duration(to: .now) / .milliseconds(1))
        let vectorCount = vectorCache.count
        let assetCount = assetCache.count
        let megabyte: UInt64 = 1_048_576
        searchStoreLogger.notice(
            "SearchStore caches loaded vectors=\(vectorCount, privacy: .public) assets=\(assetCount, privacy: .public) ms=\(milliseconds, privacy: .public) footprintMB before=\(footprintBefore / megabyte, privacy: .public) after=\(footprintAfter / megabyte, privacy: .public) peak=\(ProcessMemorySnapshot.peakFootprintBytes() / megabyte, privacy: .public) mallocMB before=\(mallocBefore / megabyte, privacy: .public) after=\(mallocAfter / megabyte, privacy: .public) vectorMB=\(vectorMB, privacy: .public)"
        )
        #endif
        try await recoverInterruptedIndexStates()
    }

    #if DEBUG
    /// `-PoolDebugMemoryProbe`: drops every in-memory cache, measures, and rebuilds them, inside the actor so nothing
    /// else changes them meanwhile. Returns one log line of megabytes: malloc bytes in use and footprint at each step,
    /// plus what the vectors alone take.
    func memoryProbe() async throws -> String {
        let megabyte = 1_048_576.0
        func reading() -> (malloc: Double, footprint: Double) {
            (
                Double(ProcessMemorySnapshot.mallocBytesInUse()) / megabyte,
                Double(ProcessMemorySnapshot.current().footprintBytes ?? 0) / megabyte,
            )
        }
        let vectorCount = vectorCache.count
        let vectorMB = Double(vectorCache.vectorByteCount) / megabyte
        let counts =
            "vectors=\(vectorCount) assets=\(assetCache.count) states=\(indexStateCache.count) signatures=\(embeddingSignatures.count)"
        let loaded = reading()
        vectorCache = VectorMatrixCache()
        let withoutVectors = reading()
        assetCache = [:]
        assetIDsByPriority = []
        idsByLocalIdentifier = [:]
        indexStateCache = [:]
        embeddingSignatures = [:]
        let dropped = reading()
        try await rebuildSearchCaches()
        let rebuilt = reading()
        func format(_ value: Double) -> String {
            String(format: "%.1f", value)
        }
        return "\(counts) vectorMB=\(format(vectorMB)) "
            + "malloc loaded=\(format(loaded.malloc)) noVectors=\(format(withoutVectors.malloc)) dropped=\(format(dropped.malloc)) rebuilt=\(format(rebuilt.malloc)) "
            + "footprint loaded=\(format(loaded.footprint)) noVectors=\(format(withoutVectors.footprint)) dropped=\(format(dropped.footprint)) rebuilt=\(format(rebuilt.footprint)) "
            + "peak=\(format(Double(ProcessMemorySnapshot.peakFootprintBytes()) / megabyte))"
    }
    #endif

    func totalDocumentCount() async throws -> Int {
        try await database.read { db in
            try SearchEmbeddingRow.fetchCount(db)
        }
    }

    func vectorSearchSnapshot() -> VectorMatrixSnapshot {
        vectorCache.snapshot()
    }

    /// Streams the in-memory index status, pushing a fresh value after every
    /// state change. No SQLite polling: the store is the single source and
    /// emits to all subscribers, who can `removeDuplicates`/throttle as needed.
    func indexStatusUpdates() -> AsyncStream<IndexStatus> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<IndexStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStatusContinuation(id) }
        }
        statusContinuations[id] = continuation
        continuation.yield(currentCachedIndexStatus())
        return stream
    }

    /// Replays one pulse after observer registration, then pings after every
    /// category-label write so consumers can recompute derived groupings
    /// without a read-before-subscribe race.
    func categoryUpdates() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeCategoryContinuation(id) }
        }
        categoryContinuations[id] = continuation
        continuation.yield(())
        return stream
    }

    func searchVectorScores(queryEmbedding: [Float],
                            topK: Int,
                            excluding excluded: Set<String> = []) async throws -> [(id: String, score: Float)] {
        try vectorCache.snapshot().search(queryEmbedding: queryEmbedding, topK: topK, excluding: excluded)
    }

    func embedding(forLocalIdentifier localIdentifier: String) async throws -> [Float]? {
        if assetCache.isEmpty {
            try await rebuildSearchCaches()
        }
        guard let id = idsByLocalIdentifier[localIdentifier],
              indexStateCache[id]?.state == .ready,
              indexStateCache[id]?.corpusSignature == corpusSignature else {
            return nil
        }
        return vectorCache.vector(id: id)
    }

    func embeddings(forLocalIdentifiers localIdentifiers: [String]) async throws -> [(
        localIdentifier: String,
        embedding: [Float],
    )] {
        if !didLoadCaches {
            try await rebuildSearchCaches()
        }

        var seen = Set<String>()
        var result = [(localIdentifier: String, embedding: [Float])]()
        result.reserveCapacity(localIdentifiers.count)
        for localIdentifier in localIdentifiers where seen.insert(localIdentifier).inserted {
            guard let id = idsByLocalIdentifier[localIdentifier],
                  indexStateCache[id]?.state == .ready,
                  indexStateCache[id]?.corpusSignature == corpusSignature,
                  let vector = vectorCache.vector(id: id) else {
                continue
            }
            result.append((localIdentifier: localIdentifier, embedding: vector))
        }
        return result
    }

    @discardableResult
    func upsertSnapshots(_ infos: [AssetInfo]) async throws -> SnapshotUpsertStats {
        let signature = corpusSignature
        let currentDate = now()
        let cachedAssets = assetCache
        let cachedIndexStates = indexStateCache
        let plans = infos.map { info in
            Self.planSnapshotUpsert(
                info: info,
                existing: cachedAssets[info.id],
                existingIndexState: cachedIndexStates[info.id],
                corpusSignature: signature,
                now: currentDate,
            )
        }
        let changedPlans = plans.filter { !$0.isUnchanged }

        var writeDuration = Duration.zero
        if !changedPlans.isEmpty {
            writeDuration = try await database.write { db in
                let clock = ContinuousClock()
                let writeStart = clock.now
                for startIndex in stride(
                    from: changedPlans.startIndex,
                    to: changedPlans.endIndex,
                    by: Self.snapshotUpsertBatchSize,
                ) {
                    let endIndex = min(startIndex + Self.snapshotUpsertBatchSize, changedPlans.endIndex)
                    let batch = changedPlans[startIndex..<endIndex]
                    let assetDrafts = batch.map { plan in
                        let asset = plan.asset
                        return SearchAssetRow.Draft(
                            id: asset.id,
                            localIdentifier: asset.localIdentifier,
                            pixelWidth: asset.pixelWidth,
                            pixelHeight: asset.pixelHeight,
                            creationDate: asset.creationDate,
                            modificationDate: asset.modificationDate,
                            indexedAt: asset.indexedAt,
                            corpusSignature: asset.corpusSignature,
                            failureReason: nil,
                        )
                    }
                    let indexStateDrafts = batch.map { plan in
                        let indexState = plan.indexState
                        return SearchAssetIndexStateRow.Draft(
                            id: indexState.id,
                            localIdentifier: indexState.localIdentifier,
                            state: indexState.state,
                            corpusSignature: indexState.corpusSignature,
                            failureReason: indexState.failureReason,
                            leaseOwner: indexState.leaseOwner,
                            leaseExpiresAt: indexState.leaseExpiresAt,
                            attemptCount: indexState.attemptCount,
                            nextAttemptAt: indexState.nextAttemptAt,
                            updatedAt: indexState.updatedAt,
                        )
                    }
                    let resetIDs = batch.compactMap { $0.shouldResetIndex ? $0.asset.id : nil }

                    try SearchAssetRow.insert {
                        assetDrafts
                    } onConflict: {
                        $0.id
                    } doUpdate: { record, excluded in
                        record.localIdentifier = excluded.localIdentifier
                        record.pixelWidth = excluded.pixelWidth
                        record.pixelHeight = excluded.pixelHeight
                        record.creationDate = excluded.creationDate
                        record.modificationDate = excluded.modificationDate
                        record.indexedAt = excluded.indexedAt
                        record.corpusSignature = excluded.corpusSignature
                    }
                    .execute(db)

                    try SearchAssetIndexStateRow.insert {
                        indexStateDrafts
                    } onConflict: {
                        $0.id
                    } doUpdate: { record, excluded in
                        record.localIdentifier = excluded.localIdentifier
                        record.state = excluded.state
                        record.corpusSignature = excluded.corpusSignature
                        record.failureReason = excluded.failureReason
                        record.leaseOwner = excluded.leaseOwner
                        record.leaseExpiresAt = excluded.leaseExpiresAt
                        record.attemptCount = excluded.attemptCount
                        record.nextAttemptAt = excluded.nextAttemptAt
                        record.updatedAt = excluded.updatedAt
                    }
                    .execute(db)

                    if !resetIDs.isEmpty {
                        try SearchEmbeddingRow
                            .where { $0.id.in(resetIDs) }
                            .delete()
                            .execute(db)
                    }
                }
                return clock.now - writeStart
            }
        }

        for plan in plans {
            let id = plan.asset.id
            let oldState = indexStateCache[id]
            assetCache[id] = plan.asset
            idsByLocalIdentifier[plan.asset.localIdentifier] = id
            indexStateCache[id] = plan.indexState
            updateCachedIndexStatus(replacing: oldState, with: plan.indexState, at: currentDate)
        }
        removeSearchArtifacts(ids: plans.compactMap { $0.shouldResetIndex ? $0.asset.id : nil })
        assetIDsByPriority = assetCache.values.sorted { lhs, rhs in
            if lhs.creationDate != rhs.creationDate {
                return (lhs.creationDate ?? .distantPast) > (rhs.creationDate ?? .distantPast)
            }
            return lhs.localIdentifier < rhs.localIdentifier
        }.map(\.id)
        nextClaimPriorityIndex = 0
        didLoadCaches = true
        let repair = try await recoverInterruptedIndexStates()
        emitIndexStatus()

        let fileSizes = storageFileSizes()
        return SnapshotUpsertStats(
            scannedCount: infos.count,
            changedCount: changedPlans.count,
            resetCount: changedPlans.filter(\.shouldResetIndex).count,
            repairedCount: repair.repairedCount,
            writeDuration: writeDuration + repair.writeDuration,
            databaseBytes: fileSizes.databaseBytes,
            walBytes: fileSizes.walBytes,
        )
    }

    func removeAssets(localIdentifiers identifiersToRemove: Set<String>) async throws {
        let removed = assetCache.values.filter { identifiersToRemove.contains($0.localIdentifier) }
        guard !removed.isEmpty else {
            return
        }

        let ids = removed.map(\.id)
        try await database.write { db in
            for chunk in ids.chunked(into: Self.deleteBatchSize) {
                try SearchAssetRow.where { $0.id.in(chunk) }.delete().execute(db)
                try SearchEmbeddingRow.where { $0.id.in(chunk) }.delete().execute(db)
                try SearchAssetIndexStateRow.where { $0.id.in(chunk) }.delete().execute(db)
                try CategoryRow.where { $0.id.in(chunk) }.delete().execute(db)
            }
        }
        vectorCache.removeBatch(ids: ids)
        for id in ids {
            indexStateCache[id] = nil
            embeddingSignatures[id] = nil
            if let localIdentifier = assetCache[id]?.localIdentifier {
                idsByLocalIdentifier[localIdentifier] = nil
            }
            assetCache[id] = nil
        }
        let removedIDs = Set(ids)
        assetIDsByPriority.removeAll { removedIDs.contains($0) }
        nextClaimPriorityIndex = 0
        markCachedIndexStatusDirty()
        emitIndexStatus()
    }

    @discardableResult
    func removeAssets(notIn localIdentifiers: Set<String>) async throws -> AssetRemoval {
        let removed = assetCache.values.filter { !localIdentifiers.contains($0.localIdentifier) }
        guard !removed.isEmpty else {
            return .none
        }

        let ids = removed.map(\.id)
        let writeDuration = try await database.write { db in
            let clock = ContinuousClock()
            let writeStart = clock.now
            for chunk in ids.chunked(into: Self.deleteBatchSize) {
                try SearchAssetRow.where { $0.id.in(chunk) }.delete().execute(db)
                try SearchEmbeddingRow.where { $0.id.in(chunk) }.delete().execute(db)
                try SearchAssetIndexStateRow.where { $0.id.in(chunk) }.delete().execute(db)
                try CategoryRow.where { $0.id.in(chunk) }.delete().execute(db)
            }
            return clock.now - writeStart
        }
        vectorCache.removeBatch(ids: ids)
        for id in ids {
            indexStateCache[id] = nil
            embeddingSignatures[id] = nil
            if let localIdentifier = assetCache[id]?.localIdentifier {
                idsByLocalIdentifier[localIdentifier] = nil
            }
            assetCache[id] = nil
        }
        let removedIDs = Set(ids)
        assetIDsByPriority.removeAll { removedIDs.contains($0) }
        nextClaimPriorityIndex = 0
        markCachedIndexStatusDirty()
        emitIndexStatus()
        return AssetRemoval(removedCount: removed.count, writeDuration: writeDuration)
    }

    func assetsNeedingIndex(localIdentifiers: Set<String>? = nil,
                            limit: Int? = nil) async throws -> [SearchAssetRow] {
        if !didLoadCaches {
            try await rebuildSearchCaches()
        }
        let records = assetIDsByPriority
            .compactMap { assetCache[$0] }
            .filter { row in
                guard localIdentifiers?.contains(row.localIdentifier) ?? true else {
                    return false
                }
                return needsIndex(id: row.id, indexState: indexStateCache[row.id])
            }
        guard let limit else {
            return records
        }
        return Array(records.prefix(limit))
    }

    func claimAssetsForIndexing(limit: Int,
                                owner: IndexingQueue.Owner,
                                leaseExpiresAt: Date,
                                localIdentifiers: Set<String>? = nil) async throws -> [SearchAssetRow] {
        guard limit > 0 else {
            return []
        }
        if !didLoadCaches {
            try await rebuildSearchCaches()
        }

        let currentDate = now()
        let ownerID = owner.rawValue
        let signature = corpusSignature
        let selection = claimableRecords(
            limit: limit,
            at: currentDate,
            localIdentifiers: localIdentifiers,
        )
        let records = selection.records
        guard !records.isEmpty else {
            nextClaimPriorityIndex = 0
            return []
        }

        let existingStates = indexStateCache
        let plannedStates = records.map { record in
            SearchAssetIndexStateRow(
                id: record.id,
                localIdentifier: record.localIdentifier,
                state: .processing,
                corpusSignature: signature,
                failureReason: nil,
                leaseOwner: ownerID,
                leaseExpiresAt: leaseExpiresAt,
                attemptCount: (existingStates[record.id]?.attemptCount ?? 0) + 1,
                nextAttemptAt: nil,
                updatedAt: currentDate,
            )
        }
        let plannedStatesByID = Dictionary(uniqueKeysWithValues: plannedStates.map { ($0.id, $0) })

        let claimedIDs = try await database.write { db in
            var claimedIDs = [String]()
            for state in plannedStates {
                let claimedID = try #sql(
                    """
                    UPDATE \(SearchAssetIndexStateRow.self)
                    SET \(quote: "state") = \(bind: state.state.rawValue),
                        \(quote: "corpusSignature") = \(bind: state.corpusSignature),
                        \(quote: "failureReason") = NULL,
                        \(quote: "leaseOwner") = \(bind: ownerID),
                        \(quote: "leaseExpiresAt") = \(bind: leaseExpiresAt),
                        \(quote: "attemptCount") = \(bind: state.attemptCount),
                        \(quote: "nextAttemptAt") = NULL,
                        \(quote: "updatedAt") = \(bind: currentDate)
                    WHERE \(SearchAssetIndexStateRow.id) = \(bind: state.id)
                      AND \(SearchAssetIndexStateRow.corpusSignature) = \(bind: signature)
                      AND (
                        \(SearchAssetIndexStateRow.nextAttemptAt) IS NULL
                        OR \(SearchAssetIndexStateRow.nextAttemptAt) <= \(bind: currentDate)
                      )
                      AND (
                        \(SearchAssetIndexStateRow.state) = \(bind: SearchIndexState.pending.rawValue)
                        OR \(SearchAssetIndexStateRow.state) = \(bind: SearchIndexState.ready.rawValue)
                        OR (
                          \(SearchAssetIndexStateRow.state) = \(bind: SearchIndexState.processing.rawValue)
                          AND (
                            \(SearchAssetIndexStateRow.leaseExpiresAt) IS NULL
                            OR \(SearchAssetIndexStateRow.leaseExpiresAt) <= \(bind: currentDate)
                          )
                        )
                      )
                    RETURNING \(SearchAssetIndexStateRow.id)
                    """,
                    as: String.self,
                )
                .fetchOne(db)
                guard let claimedID else {
                    continue
                }
                claimedIDs.append(claimedID)
            }
            return claimedIDs
        }

        let claimedIDSet = Set(claimedIDs)
        let claimedRecords = records.filter { claimedIDSet.contains($0.id) }
        defer { emitIndexStatus() }
        nextClaimPriorityIndex = claimedRecords.isEmpty ? 0 : selection.nextCursor
        for record in claimedRecords {
            guard let state = plannedStatesByID[record.id] else {
                continue
            }
            let oldState = indexStateCache[record.id]
            indexStateCache[record.id] = state
            updateCachedIndexStatus(replacing: oldState, with: state, at: currentDate)
            assetCache[record.id] = SearchAssetRow(
                id: record.id,
                localIdentifier: record.localIdentifier,
                pixelWidth: record.pixelWidth,
                pixelHeight: record.pixelHeight,
                creationDate: record.creationDate,
                modificationDate: record.modificationDate,
                indexedAt: record.indexedAt,
                corpusSignature: signature,
                failureReason: nil,
            )
        }

        return claimedRecords
    }

    func releaseLeases(owner: IndexingQueue.Owner) async throws {
        if !didLoadCaches {
            try await rebuildSearchCaches()
        }
        let ownerID = owner.rawValue
        let currentDate = now()
        let signature = corpusSignature
        let releasedStates = indexStateCache.keys.compactMap { id in
            makeReleasedLeaseState(id: id, ownerID: ownerID, currentDate: currentDate, signature: signature)
        }
        try await writeLeaseReleases(releasedStates, ownerID: ownerID, currentDate: currentDate)
    }

    func releaseLeases(ids: [String], owner: IndexingQueue.Owner) async throws {
        guard !ids.isEmpty else {
            return
        }
        if !didLoadCaches {
            try await rebuildSearchCaches()
        }
        let ownerID = owner.rawValue
        let currentDate = now()
        let signature = corpusSignature
        let releasedStates = ids.compactMap { id in
            makeReleasedLeaseState(id: id, ownerID: ownerID, currentDate: currentDate, signature: signature)
        }
        try await writeLeaseReleases(releasedStates, ownerID: ownerID, currentDate: currentDate)
    }

    func extendLease(ids: [String],
                     owner: IndexingQueue.Owner,
                     leaseExpiresAt: Date) async throws {
        guard !ids.isEmpty else {
            return
        }
        let ownerID = owner.rawValue
        let currentDate = now()
        let extendedIDs = try await database.write { db in
            var extendedIDs = [String]()
            for id in ids {
                let extendedID = try #sql(
                    """
                    UPDATE \(SearchAssetIndexStateRow.self)
                    SET \(quote: "leaseExpiresAt") = \(bind: leaseExpiresAt),
                        \(quote: "updatedAt") = \(bind: currentDate)
                    WHERE \(SearchAssetIndexStateRow.id) = \(bind: id)
                      AND \(SearchAssetIndexStateRow.state) = \(bind: SearchIndexState.processing.rawValue)
                      AND \(SearchAssetIndexStateRow.leaseOwner) = \(bind: ownerID)
                    RETURNING \(SearchAssetIndexStateRow.id)
                    """,
                    as: String.self,
                )
                .fetchOne(db)
                if let extendedID {
                    extendedIDs.append(extendedID)
                }
            }
            return extendedIDs
        }
        for id in extendedIDs where indexStateCache[id]?.state == .processing && indexStateCache[id]?.leaseOwner == ownerID {
            let oldState = indexStateCache[id]
            indexStateCache[id]?.leaseExpiresAt = leaseExpiresAt
            indexStateCache[id]?.updatedAt = currentDate
            updateCachedIndexStatus(replacing: oldState, with: indexStateCache[id], at: currentDate)
        }
        if !extendedIDs.isEmpty {
            emitIndexStatus()
        }
    }

    /// Wipes every row in every SearchEngineKit table and resets all in-memory
    /// caches. Used at sign-out so a fresh user starts with an empty index.
    /// Migrations stay in place so the schema is ready for the next session.
    func wipeAll() async throws {
        try await database.write { db in
            try #sql(
                """
                DELETE FROM "poolLocalSearchEmbeddings"
                """
            )
            .execute(db)
            try #sql(
                """
                DELETE FROM "poolLocalSearchAssetIndexStates"
                """
            )
            .execute(db)
            try #sql(
                """
                DELETE FROM "poolLocalSearchAssets"
                """
            )
            .execute(db)
            try #sql(
                """
                DELETE FROM "poolLocalSearchTileCategories"
                """
            )
            .execute(db)
        }
        assetCache.removeAll()
        assetIDsByPriority.removeAll()
        nextClaimPriorityIndex = 0
        idsByLocalIdentifier.removeAll()
        indexStateCache.removeAll()
        embeddingSignatures.removeAll()
        vectorCache = VectorMatrixCache()
        didLoadCaches = false
        cachedIndexStatus = .idle
        cachedProcessingCount = 0
        cachedIndexStatusNeedsRefresh = false
        updateIndexStatusSnapshot(.idle)
        emitIndexStatus()
    }

    func upsertIndexedDocuments(_ documents: [IndexedDocument]) async throws {
        guard !documents.isEmpty else {
            return
        }
        let now = now()
        let signature = corpusSignature
        let normalizedDocuments = documents.map { document in
            (
                asset: document.asset,
                embedding: VectorCodec.normalized(document.embedding),
            )
        }
        let attemptCounts = Dictionary(uniqueKeysWithValues: normalizedDocuments.map { document in
            (document.asset.id, indexStateCache[document.asset.id]?.attemptCount ?? 0)
        })

        try await database.write { db in
            for document in normalizedDocuments {
                let id = document.asset.id
                guard try SearchAssetRow.find(id).fetchOne(db) != nil else {
                    continue
                }
                try SearchAssetRow.find(id).update {
                    $0.indexedAt = #bind(now)
                    $0.corpusSignature = #bind(signature)
                }
                .execute(db)

                try SearchEmbeddingRow.insert {
                    SearchEmbeddingRow.Draft(
                        id: id,
                        vector: VectorCodec.data(from: document.embedding),
                        dimension: document.embedding.count,
                        corpusSignature: signature,
                        updatedAt: now,
                    )
                } onConflict: {
                    $0.id
                } doUpdate: { record, excluded in
                    record.vector = excluded.vector
                    record.dimension = excluded.dimension
                    record.corpusSignature = excluded.corpusSignature
                    record.updatedAt = excluded.updatedAt
                }
                .execute(db)

                try SearchAssetIndexStateRow.insert {
                    SearchAssetIndexStateRow.Draft(
                        id: id,
                        localIdentifier: document.asset.localIdentifier,
                        state: .ready,
                        corpusSignature: signature,
                        failureReason: nil,
                        leaseOwner: nil,
                        leaseExpiresAt: nil,
                        attemptCount: attemptCounts[id] ?? 0,
                        nextAttemptAt: nil,
                        updatedAt: now,
                    )
                } onConflict: {
                    $0.id
                } doUpdate: { record, excluded in
                    record.localIdentifier = excluded.localIdentifier
                    record.state = excluded.state
                    record.corpusSignature = excluded.corpusSignature
                    record.failureReason = excluded.failureReason
                    record.leaseOwner = excluded.leaseOwner
                    record.leaseExpiresAt = excluded.leaseExpiresAt
                    record.attemptCount = excluded.attemptCount
                    record.nextAttemptAt = excluded.nextAttemptAt
                    record.updatedAt = excluded.updatedAt
                }
                .execute(db)
            }
        }

        vectorCache.upsertBatch(normalizedDocuments.map { document in
            (id: document.asset.id, vector: document.embedding)
        })

        for document in normalizedDocuments {
            let id = document.asset.id
            let oldState = indexStateCache[id]
            let newState = SearchAssetIndexStateRow(
                id: id,
                localIdentifier: document.asset.localIdentifier,
                state: .ready,
                corpusSignature: signature,
                failureReason: nil,
                leaseOwner: nil,
                leaseExpiresAt: nil,
                attemptCount: attemptCounts[id] ?? 0,
                nextAttemptAt: nil,
                updatedAt: now,
            )
            indexStateCache[id] = newState
            updateCachedIndexStatus(replacing: oldState, with: newState, at: now)
            embeddingSignatures[id] = signature
            assetCache[id] = SearchAssetRow(
                id: id,
                localIdentifier: document.asset.localIdentifier,
                pixelWidth: document.asset.pixelWidth,
                pixelHeight: document.asset.pixelHeight,
                creationDate: document.asset.creationDate,
                modificationDate: document.asset.modificationDate,
                indexedAt: now,
                corpusSignature: signature,
                failureReason: nil,
            )
            idsByLocalIdentifier[document.asset.localIdentifier] = id
        }
        emitIndexStatus()
    }

    func finishIndexingBatch(indexedDocuments: [IndexedDocument], failures: [String: String]) async throws {
        try await upsertIndexedDocuments(indexedDocuments)
        try await markFailures(failures)
    }

    func markFailures(_ failures: [String: String]) async throws {
        guard !failures.isEmpty else {
            return
        }
        let now = now()
        let signature = corpusSignature
        let cachedAssets = assetCache
        let attemptCounts = Dictionary(uniqueKeysWithValues: failures.keys.map { id in
            (id, indexStateCache[id]?.attemptCount ?? 0)
        })
        try await database.write { db in
            for (id, reason) in failures {
                guard let asset = cachedAssets[id] else {
                    continue
                }
                try SearchAssetRow.find(id).update {
                    $0.indexedAt = #bind(nil as Date?)
                }
                .execute(db)
                try SearchEmbeddingRow.find(id).delete().execute(db)

                try SearchAssetIndexStateRow.insert {
                    SearchAssetIndexStateRow.Draft(
                        id: id,
                        localIdentifier: asset.localIdentifier,
                        state: .failed,
                        corpusSignature: signature,
                        failureReason: reason,
                        leaseOwner: nil,
                        leaseExpiresAt: nil,
                        attemptCount: attemptCounts[id] ?? 0,
                        nextAttemptAt: nil,
                        updatedAt: now,
                    )
                } onConflict: {
                    $0.id
                } doUpdate: { record, excluded in
                    record.localIdentifier = excluded.localIdentifier
                    record.state = excluded.state
                    record.corpusSignature = excluded.corpusSignature
                    record.failureReason = excluded.failureReason
                    record.leaseOwner = excluded.leaseOwner
                    record.leaseExpiresAt = excluded.leaseExpiresAt
                    record.attemptCount = excluded.attemptCount
                    record.nextAttemptAt = excluded.nextAttemptAt
                    record.updatedAt = excluded.updatedAt
                }
                .execute(db)
            }
        }
        vectorCache.removeBatch(ids: Array(failures.keys))
        for (id, reason) in failures {
            guard let record = assetCache[id] else {
                continue
            }
            let oldState = indexStateCache[id]
            let newState = SearchAssetIndexStateRow(
                id: id,
                localIdentifier: record.localIdentifier,
                state: .failed,
                corpusSignature: signature,
                failureReason: reason,
                leaseOwner: nil,
                leaseExpiresAt: nil,
                attemptCount: attemptCounts[id] ?? 0,
                nextAttemptAt: nil,
                updatedAt: now,
            )
            indexStateCache[id] = newState
            updateCachedIndexStatus(replacing: oldState, with: newState, at: now)
            assetCache[id] = SearchAssetRow(
                id: id,
                localIdentifier: record.localIdentifier,
                pixelWidth: record.pixelWidth,
                pixelHeight: record.pixelHeight,
                creationDate: record.creationDate,
                modificationDate: record.modificationDate,
                indexedAt: nil,
                corpusSignature: record.corpusSignature,
                failureReason: nil,
            )
            embeddingSignatures[id] = nil
        }
        emitIndexStatus()
    }

    func records(for ids: [String]) async throws -> [String: SearchAssetRow] {
        guard !ids.isEmpty else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: ids.compactMap { id in
            guard indexStateCache[id]?.state == .ready, indexStateCache[id]?.corpusSignature == corpusSignature else {
                return nil
            }
            guard let record = assetCache[id] else {
                return nil
            }
            return (id, record)
        })
    }

    func emitCategoryUpdate() {
        for continuation in categoryContinuations.values {
            continuation.yield(())
        }
    }

    private func removeStatusContinuation(_ id: UUID) {
        statusContinuations[id] = nil
    }

    private func removeCategoryContinuation(_ id: UUID) {
        categoryContinuations[id] = nil
    }

    private func currentCachedIndexStatus() -> IndexStatus {
        guard didLoadCaches else {
            return currentIndexStatusSnapshot
        }
        if cachedIndexStatusNeedsRefresh {
            refreshCachedIndexStatus(at: now())
        }
        updateIndexStatusSnapshot(cachedIndexStatus)
        return cachedIndexStatus
    }

    private func refreshCachedIndexStatus(at currentDate: Date) {
        let snapshot = makeIndexStatus(at: currentDate)
        cachedIndexStatus = snapshot.status
        cachedProcessingCount = snapshot.processingCount
        cachedIndexStatusNeedsRefresh = false
        updateIndexStatusSnapshot(snapshot.status)
    }

    private func markCachedIndexStatusDirty() {
        cachedIndexStatusNeedsRefresh = true
    }

    /// Pushes the current status to all subscribers. Must be called on every
    /// path that mutates `indexStateCache`, on the always-run branch (not after
    /// a guard that skips the no-op case) — the onboarding readiness gate is
    /// driven by this stream, so a missed emit can stall it.
    private func emitIndexStatus() {
        let status = currentCachedIndexStatus()
        guard !statusContinuations.isEmpty else {
            return
        }
        for continuation in statusContinuations.values {
            continuation.yield(status)
        }
    }

    private func updateCachedIndexStatus(replacing oldState: SearchAssetIndexStateRow?,
                                         with newState: SearchAssetIndexStateRow?,
                                         at currentDate: Date) {
        guard !cachedIndexStatusNeedsRefresh else {
            return
        }

        var queuedCount = cachedIndexStatus.queuedCount
        var indexedCount = cachedIndexStatus.indexedCount
        var failedCount = cachedIndexStatus.failedCount
        var processingCount = cachedProcessingCount

        applyStatusDelta(
            from: oldState,
            delta: -1,
            queuedCount: &queuedCount,
            indexedCount: &indexedCount,
            failedCount: &failedCount,
            processingCount: &processingCount,
        )
        applyStatusDelta(
            from: newState,
            delta: 1,
            queuedCount: &queuedCount,
            indexedCount: &indexedCount,
            failedCount: &failedCount,
            processingCount: &processingCount,
        )

        cachedProcessingCount = max(processingCount, 0)
        cachedIndexStatus = IndexStatus(
            queuedCount: max(queuedCount, 0),
            indexedCount: max(indexedCount, 0),
            failedCount: max(failedCount, 0),
            isProcessing: cachedProcessingCount > 0,
            lastUpdatedAt: max(cachedIndexStatus.lastUpdatedAt, newState?.updatedAt ?? currentDate),
        )
        updateIndexStatusSnapshot(cachedIndexStatus)
    }

    private nonisolated func updateIndexStatusSnapshot(_ status: IndexStatus) {
        indexStatusSnapshot.withLock { $0 = status }
    }

    private func applyStatusDelta(from state: SearchAssetIndexStateRow?,
                                  delta: Int,
                                  queuedCount: inout Int,
                                  indexedCount: inout Int,
                                  failedCount: inout Int,
                                  processingCount: inout Int) {
        guard let state, state.corpusSignature == corpusSignature else {
            return
        }

        switch state.state {
        case .pending:
            queuedCount += delta

        case .processing:
            queuedCount += delta
            processingCount += delta

        case .ready:
            indexedCount += delta

        case .failed:
            failedCount += delta
        }
    }

    private func makeIndexStatus(at _: Date) -> (status: IndexStatus, processingCount: Int) {
        var pendingCount = 0
        var processingCount = 0
        var indexedCount = 0
        var failedCount = 0
        var lastUpdatedAt = Date.distantPast

        for state in indexStateCache.values where state.corpusSignature == corpusSignature {
            switch state.state {
            case .pending: pendingCount += 1
            case .processing: processingCount += 1
            case .ready: indexedCount += 1
            case .failed: failedCount += 1
            }
            if state.updatedAt > lastUpdatedAt {
                lastUpdatedAt = state.updatedAt
            }
        }

        return (
            IndexStatus(
                queuedCount: pendingCount + processingCount,
                indexedCount: indexedCount,
                failedCount: failedCount,
                isProcessing: processingCount > 0,
                lastUpdatedAt: lastUpdatedAt,
            ),
            processingCount,
        )
    }

    /// Returns up to `limit` claimable records starting from the priority
    /// cursor, wrapping once so assets that became claimable behind the cursor
    /// (lease expiries, retries) are still picked up. `nextCursor` is where the
    /// next claim should resume so indexing doesn't re-scan the already-indexed
    /// front of the recent-first priority list every batch.
    private func claimableRecords(limit: Int,
                                  at currentDate: Date,
                                  localIdentifiers: Set<String>?) -> (records: [SearchAssetRow], nextCursor: Int) {
        let count = assetIDsByPriority.count
        guard limit > 0, count > 0 else {
            return ([], 0)
        }

        let signature = corpusSignature
        let start = nextClaimPriorityIndex % count
        var records = [SearchAssetRow]()
        records.reserveCapacity(limit)
        var cursor = start
        var scanned = 0

        while scanned < count, records.count < limit {
            let index = cursor % count
            cursor += 1
            scanned += 1
            guard let record = assetCache[assetIDsByPriority[index]] else {
                continue
            }
            guard localIdentifiers?.contains(record.localIdentifier) ?? true else {
                continue
            }
            guard Self.isClaimableForIndexing(
                id: record.id,
                indexState: indexStateCache[record.id],
                at: currentDate,
                corpusSignature: signature,
                hasCurrentArtifacts: record.indexedAt != nil
                    && record.corpusSignature == signature
                    && embeddingSignatures[record.id] == signature,
            ) else {
                continue
            }
            records.append(record)
        }

        return (records, records.isEmpty ? 0 : cursor % count)
    }

    private func makeReleasedLeaseState(id: String,
                                        ownerID: String,
                                        currentDate: Date,
                                        signature: String) -> SearchAssetIndexStateRow? {
        guard let state = indexStateCache[id] else {
            return nil
        }
        guard state.state == .processing, state.leaseOwner == ownerID else {
            return nil
        }
        guard let asset = assetCache[id] else {
            return nil
        }
        let nextState: SearchIndexState = hasCurrentSearchArtifacts(id: id) ? .ready : .pending
        return SearchAssetIndexStateRow(
            id: id,
            localIdentifier: asset.localIdentifier,
            state: nextState,
            corpusSignature: signature,
            failureReason: nil,
            leaseOwner: nil,
            leaseExpiresAt: nil,
            attemptCount: state.attemptCount,
            nextAttemptAt: nil,
            updatedAt: currentDate,
        )
    }

    private func writeLeaseReleases(_ releasedStates: [SearchAssetIndexStateRow],
                                    ownerID: String,
                                    currentDate: Date) async throws {
        guard !releasedStates.isEmpty else {
            return
        }

        let releasedIDs = try await database.write { db in
            var releasedIDs = [String]()
            for state in releasedStates {
                let releasedID = try #sql(
                    """
                    UPDATE \(SearchAssetIndexStateRow.self)
                    SET \(quote: "state") = \(bind: state.state.rawValue),
                        \(quote: "corpusSignature") = \(bind: state.corpusSignature),
                        \(quote: "failureReason") = NULL,
                        \(quote: "leaseOwner") = NULL,
                        \(quote: "leaseExpiresAt") = NULL,
                        \(quote: "nextAttemptAt") = NULL,
                        \(quote: "updatedAt") = \(bind: currentDate)
                    WHERE \(SearchAssetIndexStateRow.id) = \(bind: state.id)
                      AND \(SearchAssetIndexStateRow.leaseOwner) = \(bind: ownerID)
                    RETURNING \(SearchAssetIndexStateRow.id)
                    """,
                    as: String.self,
                )
                .fetchOne(db)
                if let releasedID {
                    releasedIDs.append(releasedID)
                }
            }
            return releasedIDs
        }

        let releasedIDSet = Set(releasedIDs)
        for state in releasedStates where releasedIDSet.contains(state.id) {
            let oldState = indexStateCache[state.id]
            indexStateCache[state.id] = state
            updateCachedIndexStatus(replacing: oldState, with: state, at: currentDate)
        }
        if !releasedIDs.isEmpty {
            nextClaimPriorityIndex = 0
        }
        emitIndexStatus()
    }

    private func rebuildSearchCaches() async throws {
        // Every row decoded from SQLite carries its own copy of the 468-character signature; sharing the
        // store's string keeps one buffer per corpus instead of one per row per table.
        let corpusSignature = corpusSignature
        // Every cache is filled straight from cursors inside the read. Decoding whole arrays first and copying them
        // into the dictionaries kept both alive at the peak, and malloc keeps those freed pages in the footprint.
        // Ids and local identifiers decoded again by the later tables reuse the asset row's strings, so each id is
        // one buffer however many caches key on it. The embeddings stream into the vector matrix, sized up front:
        // holding every row's blob beside the matrix doubled the peak at a cold launch (about 290 MB at 47k photos).
        let loaded = try await database.read { db in
            var caches = LoadedSearchCaches()
            let assetCount = try SearchAssetRow.fetchCount(db)
            caches.assets.reserveCapacity(assetCount)
            caches.idsByPriority.reserveCapacity(assetCount)
            caches.idsByLocalIdentifier.reserveCapacity(assetCount)
            let assetCursor = try SearchAssetRow
                .order { ($0.creationDate.desc(), $0.localIdentifier.asc()) }
                .fetchCursor(db)
            while var asset = try assetCursor.next() {
                if asset.corpusSignature == corpusSignature {
                    asset.corpusSignature = corpusSignature
                }
                caches.assets[asset.id] = asset
                caches.idsByPriority.append(asset.id)
                caches.idsByLocalIdentifier[asset.localIdentifier] = asset.id
            }

            caches.indexStates.reserveCapacity(try SearchAssetIndexStateRow.fetchCount(db))
            let stateCursor = try SearchAssetIndexStateRow.all.fetchCursor(db)
            while var state = try stateCursor.next() {
                if state.corpusSignature == corpusSignature {
                    state.corpusSignature = corpusSignature
                }
                if let asset = caches.assets[state.id] {
                    state.id = asset.id
                    if state.localIdentifier == asset.localIdentifier {
                        state.localIdentifier = asset.localIdentifier
                    }
                }
                caches.indexStates[state.id] = state
            }

            let indexedCount = caches.assets.values.count { asset in
                asset.indexedAt != nil && asset.corpusSignature == corpusSignature
            }
            caches.vectors.reserveCapacity(rows: indexedCount)
            caches.embeddingSignatures.reserveCapacity(indexedCount)
            let embeddingCursor = try SearchEmbeddingRow.all.fetchCursor(db)
            while let row = try embeddingCursor.next() {
                guard row.corpusSignature == corpusSignature,
                      let asset = caches.assets[row.id],
                      asset.indexedAt != nil,
                      asset.corpusSignature == corpusSignature else {
                    continue
                }
                caches.vectors.appendStored(id: asset.id, data: row.vector, dimension: row.dimension)
                caches.embeddingSignatures[asset.id] = corpusSignature
            }
            return caches
        }
        assetCache = loaded.assets
        assetIDsByPriority = loaded.idsByPriority
        nextClaimPriorityIndex = 0
        idsByLocalIdentifier = loaded.idsByLocalIdentifier
        indexStateCache = loaded.indexStates
        didLoadCaches = true
        vectorCache = loaded.vectors
        embeddingSignatures = loaded.embeddingSignatures
        refreshCachedIndexStatus(at: now())
        emitIndexStatus()
    }

    @discardableResult
    private func recoverInterruptedIndexStates() async throws -> IndexStateRepair {
        let currentDate = now()
        let signature = corpusSignature
        let repairedStates = indexStateCache.compactMap { id, state -> SearchAssetIndexStateRow? in
            guard let asset = assetCache[id] else {
                return nil
            }
            guard state.corpusSignature == signature else {
                return nil
            }

            switch state.state {
            case .pending:
                let nextState: SearchIndexState = hasCurrentSearchArtifacts(id: id) ? .ready : .pending
                guard nextState != state.state || state.failureReason != nil else {
                    return nil
                }
                return SearchAssetIndexStateRow(
                    id: id,
                    localIdentifier: asset.localIdentifier,
                    state: nextState,
                    corpusSignature: signature,
                    failureReason: nil,
                    leaseOwner: nil,
                    leaseExpiresAt: nil,
                    attemptCount: state.attemptCount,
                    nextAttemptAt: nil,
                    updatedAt: currentDate,
                )

            case .processing:
                // Multiple index clients in this process still respect each
                // other's leases. A different launch cannot have a live task,
                // so recover its rows immediately instead of waiting 120 seconds.
                if IndexingQueue.isOwnedByCurrentProcess(state.leaseOwner),
                   let leaseExpiresAt = state.leaseExpiresAt,
                   leaseExpiresAt > currentDate {
                    return nil
                }
                let nextState: SearchIndexState = hasCurrentSearchArtifacts(id: id) ? .ready : .pending
                guard nextState != state.state || state.failureReason != nil else {
                    return nil
                }
                return SearchAssetIndexStateRow(
                    id: id,
                    localIdentifier: asset.localIdentifier,
                    state: nextState,
                    corpusSignature: signature,
                    failureReason: nil,
                    leaseOwner: nil,
                    leaseExpiresAt: nil,
                    attemptCount: state.attemptCount,
                    nextAttemptAt: nil,
                    updatedAt: currentDate,
                )

            case .ready:
                guard !hasCurrentSearchArtifacts(id: id) else {
                    return nil
                }
                return SearchAssetIndexStateRow(
                    id: id,
                    localIdentifier: asset.localIdentifier,
                    state: .pending,
                    corpusSignature: signature,
                    failureReason: nil,
                    leaseOwner: nil,
                    leaseExpiresAt: nil,
                    attemptCount: state.attemptCount,
                    nextAttemptAt: nil,
                    updatedAt: currentDate,
                )

            case .failed:
                // Retry policy: flip back to .pending when either
                // - 6 hours have elapsed AND the asset has been modified
                //   since the failure (image pixels likely changed), OR
                // - 7 days have elapsed regardless of modification (escape
                //   hatch for transient missing-resources errors).
                let failedAt = state.updatedAt
                let elapsedSinceFailure = currentDate.timeIntervalSince(failedAt)
                let modifiedAfterFailure = (asset.modificationDate ?? .distantPast) > failedAt
                let cooldownExpired = elapsedSinceFailure >= Self.failureRetryCooldown
                let weeklyForcedRetry = elapsedSinceFailure >= Self.failureWeeklyRetryInterval
                guard (cooldownExpired && modifiedAfterFailure) || weeklyForcedRetry else {
                    return nil
                }
                return SearchAssetIndexStateRow(
                    id: id,
                    localIdentifier: asset.localIdentifier,
                    state: .pending,
                    corpusSignature: signature,
                    failureReason: nil,
                    leaseOwner: nil,
                    leaseExpiresAt: nil,
                    attemptCount: state.attemptCount,
                    nextAttemptAt: nil,
                    updatedAt: currentDate,
                )
            }
        }
        guard !repairedStates.isEmpty else {
            return .none
        }

        let repairedDrafts = repairedStates.map { state in
            SearchAssetIndexStateRow.Draft(
                id: state.id,
                localIdentifier: state.localIdentifier,
                state: state.state,
                corpusSignature: state.corpusSignature,
                failureReason: state.failureReason,
                leaseOwner: state.leaseOwner,
                leaseExpiresAt: state.leaseExpiresAt,
                attemptCount: state.attemptCount,
                nextAttemptAt: state.nextAttemptAt,
                updatedAt: state.updatedAt,
            )
        }
        let writeDuration = try await database.write { db in
            let clock = ContinuousClock()
            let writeStart = clock.now
            for chunk in repairedDrafts.chunked(into: Self.snapshotUpsertBatchSize) {
                try SearchAssetIndexStateRow.insert {
                    chunk
                } onConflict: {
                    $0.id
                } doUpdate: { record, excluded in
                    record.localIdentifier = excluded.localIdentifier
                    record.state = excluded.state
                    record.corpusSignature = excluded.corpusSignature
                    record.failureReason = excluded.failureReason
                    record.leaseOwner = excluded.leaseOwner
                    record.leaseExpiresAt = excluded.leaseExpiresAt
                    record.attemptCount = excluded.attemptCount
                    record.nextAttemptAt = excluded.nextAttemptAt
                    record.updatedAt = excluded.updatedAt
                }
                .execute(db)
            }
            return clock.now - writeStart
        }

        for state in repairedStates {
            let oldState = indexStateCache[state.id]
            indexStateCache[state.id] = state
            updateCachedIndexStatus(replacing: oldState, with: state, at: currentDate)
        }
        nextClaimPriorityIndex = 0
        emitIndexStatus()
        return IndexStateRepair(repairedCount: repairedStates.count, writeDuration: writeDuration)
    }

    private func hasCurrentSearchArtifacts(id: String) -> Bool {
        assetCache[id]?.indexedAt != nil
            && assetCache[id]?.corpusSignature == corpusSignature
            && embeddingSignatures[id] == corpusSignature
    }

    private func needsIndex(id: String, indexState: SearchAssetIndexStateRow?) -> Bool {
        let hasCurrentArtifacts = hasCurrentSearchArtifacts(id: id)
        return Self.isClaimableForIndexing(
            id: id,
            indexState: indexState,
            at: now(),
            corpusSignature: corpusSignature,
            hasCurrentArtifacts: hasCurrentArtifacts,
        )
    }

    private func removeSearchArtifacts(ids: [String]) {
        vectorCache.removeBatch(ids: ids)
        for id in ids {
            embeddingSignatures[id] = nil
        }
    }

}

// MARK: - LoadedSearchCaches

/// What `rebuildSearchCaches()` reads in one transaction, built in place from cursors.
private struct LoadedSearchCaches: Sendable {
    var assets = [String: SearchAssetRow]()
    var idsByPriority = [String]()
    var idsByLocalIdentifier = [String: String]()
    var indexStates = [String: SearchAssetIndexStateRow]()
    var vectors = VectorMatrixCache()
    var embeddingSignatures = [String: String]()
}

// MARK: - SnapshotUpsertPlan

private struct SnapshotUpsertPlan {
    let asset: SearchAssetRow
    let indexState: SearchAssetIndexStateRow
    let shouldResetIndex: Bool
    let isUnchanged: Bool
}
