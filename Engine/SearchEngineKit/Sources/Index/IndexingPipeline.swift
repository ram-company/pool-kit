import AsyncAlgorithms
import Foundation
import IndexingPipelineKit
import os

private let signposter = OSSignposter(subsystem: "com.pool.local-search", category: "pipeline")
#if DEBUG
/// Per-batch cost of the on-device index (counts, milliseconds and thermal state only, never an identifier), read with
/// `log stream --predicate 'subsystem == "day.pool.debug" AND category == "IndexCost"'` to size a full library.
private let indexCostLog = Logger(subsystem: "day.pool.debug", category: "IndexCost")

private func thermalName() -> String {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: "nominal"
    case .fair: "fair"
    case .serious: "serious"
    case .critical: "critical"
    @unknown default: "unknown"
    }
}
#endif

// MARK: - IndexingPipeline

struct IndexingPipeline: Sendable {

    static let preprocessBatchLookahead = 2
    static let preprocessRecordConcurrency = 10
    /// Once half a batch has its images, the rest get this long; later ones (an iCloud original PhotoKit is still
    /// looking for) go back to pending so the batch is embedded without waiting for them.
    static let stragglerGrace = Duration.seconds(3)

    private static let preheatLookaheadBatches = 3

    // MARK: Properties

    let embedder: Embedder
    let assetProvider: any AssetProvider
    let store: SearchStore
    let corpusSignature: String
    let targetImageSize: CGSize
    let leaseExpiration: @Sendable () -> Date
    let maximumAssetCount: Int?
    let allowedLocalIdentifiers: Set<String>?
    let computeMode: IndexingComputeMode?

    let liveEmbeddedCounter: OSAllocatedUnfairLock<Int>

    private let aneTimingState = OSAllocatedUnfairLock<ANETiming>(initialState: ANETiming())
    /// Assets already released once as stragglers by this pipeline.
    private let stragglers = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    func run(owner: IndexingQueue.Owner) async throws -> Int {
        let runState = signposter.beginInterval(
            "pipeline.run",
            id: signposter.makeSignpostID(),
            "lookahead=\(Self.preprocessBatchLookahead)",
        )
        defer { signposter.endInterval("pipeline.run", runState) }

        let imageModelStart = DispatchTime.now().uptimeNanoseconds
        #if DEBUG
        let thermalAtStart = thermalName()
        let modeName = computeMode?.description ?? "automatic"
        indexCostLog.notice(
            "run start mode=\(modeName, privacy: .public) maximum=\(maximumAssetCount ?? -1, privacy: .public) scoped=\(allowedLocalIdentifiers?.count ?? -1, privacy: .public) thermal=\(thermalAtStart, privacy: .public)"
        )
        #endif
        let imageModelTask = Task {
            try await embedder.prepareForImageIndexing(mode: computeMode)
        }
        let initiallyPreheatedIDs = await preheatInitialAssets(targetSize: targetImageSize)
        defer {
            if !initiallyPreheatedIDs.isEmpty {
                let targetSize = targetImageSize
                Task.detached(priority: .utility) { [assetProvider] in
                    await assetProvider.stopPreheating(ids: initiallyPreheatedIDs, targetSize: targetSize)
                }
            }
        }
        defer {
            imageModelTask.cancel()
        }
        let batchSize = try await withTaskCancellationHandler {
            try await imageModelTask.value
        } onCancel: {
            imageModelTask.cancel()
        }
        #if DEBUG
        let modelMs = milliseconds(since: imageModelStart)
        indexCostLog.notice(
            "model ready batch=\(batchSize, privacy: .public) ms=\(modelMs, privacy: .public)"
        )
        #endif
        log.debug("[SearchEngineKit] Image indexing model prepared", context: [
            "batchSize": "\(batchSize)",
            "computeMode": computeMode?.description ?? "automatic",
            "durationMs": "\(milliseconds(since: imageModelStart))",
        ])

        let claimChannel = AsyncChannel<ClaimedBatch>()
        let packedChannel = AsyncChannel<PackedBatch>()
        let (embeddedStream, embeddedContinuation) = AsyncStream<EmbeddedBatch>.makeStream(
            bufferingPolicy: .unbounded
        )
        let processedCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await producer(claimChannel: claimChannel, owner: owner, batchSize: batchSize)
            }
            group.addTask {
                try await stageA(input: claimChannel, output: packedChannel, owner: owner)
            }
            group.addTask {
                try await stageB(input: packedChannel, output: embeddedContinuation)
            }
            group.addTask {
                try await stageC(input: embeddedStream, counter: processedCounter)
            }

            try await group.waitForAll()
        }

        return processedCounter.withLock { $0 }
    }

    private func producer(claimChannel: AsyncChannel<ClaimedBatch>,
                          owner: IndexingQueue.Owner,
                          batchSize: Int) async throws {
        defer { claimChannel.finish() }
        var processed = 0
        let claimSize = max(1, batchSize)
        let targetSize = targetImageSize

        var preheatedWindow = [[String]]()
        preheatedWindow.reserveCapacity(Self.preheatLookaheadBatches + 1)

        defer {
            let stale = preheatedWindow
            Task.detached(priority: .utility) { [assetProvider] in
                for ids in stale {
                    await assetProvider.stopPreheating(ids: ids, targetSize: targetSize)
                }
            }
        }

        while withinBudget(processed) {
            try Task.checkCancellation()
            let remaining = maximumAssetCount.map { max(0, $0 - processed) }
            let claimLimit = remaining.map { min(claimSize, $0) } ?? claimSize
            guard claimLimit > 0 else {
                break
            }

            let claimStart = DispatchTime.now().uptimeNanoseconds
            let records = try await store.claimAssetsForIndexing(
                limit: claimLimit,
                owner: owner,
                leaseExpiresAt: leaseExpiration(),
                localIdentifiers: allowedLocalIdentifiers,
            )
            guard !records.isEmpty else {
                break
            }
            IndexingStageTimings.record(IndexingStageTimings.claim, since: claimStart, items: records.count)

            let identifiers = records.map(\.localIdentifier)
            await assetProvider.startPreheating(ids: identifiers, targetSize: targetSize)
            preheatedWindow.append(identifiers)

            if preheatedWindow.count > Self.preheatLookaheadBatches {
                let stale = preheatedWindow.removeFirst()
                await assetProvider.stopPreheating(ids: stale, targetSize: targetSize)
            }

            await claimChannel.send(ClaimedBatch(records: records))
            processed += records.count
        }
    }

    private func stageA(input: AsyncChannel<ClaimedBatch>,
                        output: AsyncChannel<PackedBatch>,
                        owner: IndexingQueue.Owner) async throws {
        defer { output.finish() }
        let lookahead = Self.preprocessBatchLookahead

        try await withThrowingTaskGroup(of: PackedBatch.self) { stageGroup in
            var inflight = 0
            for await claimed in input {
                try Task.checkCancellation()
                stageGroup.addTask {
                    try await decodeAndPack(claimed.records, owner: owner)
                }
                inflight += 1
                while inflight >= lookahead {
                    guard let packed = try await stageGroup.next() else {
                        break
                    }
                    await output.send(packed)
                    inflight -= 1
                }
            }
            for try await packed in stageGroup {
                await output.send(packed)
            }
        }
    }

    private func decodeAndPack(_ records: [SearchAssetRow], owner: IndexingQueue.Owner) async throws -> PackedBatch {
        let loadStart = DispatchTime.now().uptimeNanoseconds
        let prepared = try await preprocessOneBatch(records)
        IndexingStageTimings.record(IndexingStageTimings.load, since: loadStart, items: prepared.assets.count)
        if !prepared.deferredIDs.isEmpty {
            // Stragglers go back to pending without a failure, so the batch is embedded without them and they are
            // claimed again once the claim order comes back round.
            try await store.releaseLeases(ids: prepared.deferredIDs, owner: owner)
        }
        guard !prepared.assets.isEmpty else {
            return PackedBatch(
                claimed: records,
                assets: [],
                failures: prepared.failures,
                packed: nil,
            )
        }
        let packStart = DispatchTime.now().uptimeNanoseconds
        let packed = try await embedder.prepareImageBatch(prepared.images)
        IndexingStageTimings.record(IndexingStageTimings.pack, since: packStart, items: prepared.assets.count)
        return PackedBatch(
            claimed: records,
            assets: prepared.assets,
            failures: prepared.failures,
            packed: packed,
        )
    }

    private func stageB(input: AsyncChannel<PackedBatch>,
                        output: AsyncStream<EmbeddedBatch>.Continuation) async throws {
        defer { output.finish() }

        for await batch in input {
            try Task.checkCancellation()
            do {
                try await embed(batch: batch, output: output)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if error.indicatesBackgroundGPUDenial {
                    let nsError = error as NSError
                    log.info("[SearchEngineKit] Stage B interrupted by background GPU denial", context: [
                        "error": error.localizedDescription,
                        "domain": nsError.domain,
                        "code": "\(nsError.code)",
                    ])
                    throw error
                }
                log.error("[SearchEngineKit] Stage B batch failed; continuing", context: [
                    "error": error.localizedDescription
                ])
            }
        }
    }

    private func embed(batch: PackedBatch,
                       output: AsyncStream<EmbeddedBatch>.Continuation) async throws {
        guard let packed = batch.packed else {
            output.yield(EmbeddedBatch(claimed: batch.claimed, documents: [], failures: batch.failures))
            return
        }

        let stageBState = signposter.beginInterval(
            "stageB.embed",
            id: signposter.makeSignpostID(),
            "count=\(batch.assets.count)",
        )
        let predictStart = DispatchTime.now().uptimeNanoseconds
        let idleMs = aneTimingState.withLock { state -> Double in
            guard let lastEnd = state.lastPredictEndNs else {
                return 0
            }
            return Double(predictStart &- lastEnd) / 1_000_000
        }

        do {
            let embeddings = try await embedder.runImageBatchPrediction(packed)
            IndexingStageTimings.record(IndexingStageTimings.embed, since: predictStart, items: batch.assets.count)
            signposter.endInterval("stageB.embed", stageBState)

            let predictEnd = DispatchTime.now().uptimeNanoseconds
            let predictMs = Double(predictEnd &- predictStart) / 1_000_000
            #if DEBUG
            let embedCount = batch.assets.count
            let embedMs = Int(predictMs)
            let thermal = thermalName()
            indexCostLog.notice(
                "stageB count=\(embedCount, privacy: .public) ms=\(embedMs, privacy: .public) thermal=\(thermal, privacy: .public)"
            )
            #endif
            log.debug("[SearchEngineKit] Stage B ANE prediction completed", context: [
                "count": EngineLog.loggableCount(batch.assets.count),
                "durationMs": "\(Int(predictMs))",
                "aneIdleMs": "\(Int(idleMs))",
            ])
            aneTimingState.withLock { state in
                state.lastPredictEndNs = predictEnd
                state.batchCount += 1
                if state.batchCount % 4 == 0 {
                    log.info(
                        "[SearchEngineKit] batch=\(state.batchCount) count=\(batch.assets.count) predictMs=\(String(format: "%.0f", predictMs)) aneIdleMs=\(String(format: "%.0f", idleMs))"
                    )
                }
            }

            var docs = [IndexedDocument]()
            var failures = batch.failures
            docs.reserveCapacity(batch.assets.count)
            for (i, asset) in batch.assets.enumerated() {
                guard let embedding = embeddings.indices.contains(i) ? embeddings[i] : nil else {
                    failures[asset.id] = SearchError.embeddingUnavailable.localizedDescription
                    continue
                }
                docs.append(IndexedDocument(asset: asset, embedding: embedding))
            }

            let yieldedCount = docs.count
            output.yield(EmbeddedBatch(claimed: batch.claimed, documents: docs, failures: failures))
            liveEmbeddedCounter.withLock { $0 += yieldedCount }
        } catch is CancellationError {
            signposter.endInterval("stageB.embed", stageBState)
            throw CancellationError()
        } catch {
            signposter.endInterval("stageB.embed", stageBState)
            try Task.checkCancellation()
            if error.indicatesBackgroundGPUDenial {
                throw error
            }
            var failures = batch.failures
            for asset in batch.assets {
                failures[asset.id] = error.localizedDescription
            }
            try await store.finishIndexingBatch(indexedDocuments: [], failures: failures, claimed: batch.claimed)
            throw error
        }
    }

    private func stageC(input: AsyncStream<EmbeddedBatch>,
                        counter: OSAllocatedUnfairLock<Int>) async throws {
        for await batch in input {
            try Task.checkCancellation()

            do {
                let writeStart = DispatchTime.now().uptimeNanoseconds
                try await store.finishIndexingBatch(
                    indexedDocuments: batch.documents,
                    failures: batch.failures,
                    claimed: batch.claimed,
                )
                IndexingStageTimings.record(IndexingStageTimings.write, since: writeStart, items: batch.documents.count)
                log.debug("[SearchEngineKit] Stage C SQLite write completed", context: [
                    "indexedCount": EngineLog.loggableCount(batch.documents.count),
                    "failedCount": EngineLog.loggableCount(batch.failures.count),
                    "durationMs": "\(milliseconds(since: writeStart))",
                ])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log.error("[SearchEngineKit] Stage C batch failed; continuing", context: [
                    "error": error.localizedDescription
                ])
            }

            counter.withLock { $0 += batch.documents.count + batch.failures.count }
        }
    }

    // MARK: Helpers

    private func withinBudget(_ processed: Int) -> Bool {
        guard let maximumAssetCount else {
            return true
        }
        return processed < maximumAssetCount
    }

    private func milliseconds(since start: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000)
    }

    private func preheatInitialAssets(targetSize: CGSize) async -> [String] {
        do {
            let records = try await store.assetsNeedingIndex(
                localIdentifiers: allowedLocalIdentifiers,
                limit: IndexingQueue.maxConcurrentAssetPreparations,
            )
            let ids = records.map(\.localIdentifier)
            guard !ids.isEmpty else {
                return []
            }
            let startedAt = DispatchTime.now().uptimeNanoseconds
            await assetProvider.startPreheating(ids: ids, targetSize: targetSize)
            log.debug("[SearchEngineKit] Initial image preheat started", context: [
                "count": EngineLog.loggableCount(ids.count),
                "durationMs": "\(milliseconds(since: startedAt))",
            ])
            return ids
        } catch is CancellationError {
            return []
        } catch {
            log.error("[SearchEngineKit] Initial image preheat failed", context: [
                "error": error.localizedDescription
            ])
            return []
        }
    }

    private func preprocessOneBatch(_ records: [SearchAssetRow]) async throws -> PreparedBatch {
        try Task.checkCancellation()
        let assetProvider = assetProvider
        let corpusSignature = corpusSignature
        let targetSize = targetImageSize
        let startedAt = DispatchTime.now().uptimeNanoseconds

        let stageAState = signposter.beginInterval(
            "stageA.preprocess",
            id: signposter.makeSignpostID(),
            "count=\(records.count)",
        )
        defer { signposter.endInterval("stageA.preprocess", stageAState) }

        let recordConcurrency = min(Self.preprocessRecordConcurrency, records.count)
        let stragglerGrace = Self.stragglerGrace
        let results = await withTaskGroup(of: PreprocessResult?.self) { group in
            var iterator = records.enumerated().makeIterator()
            var inflight = 0
            while inflight < recordConcurrency, let (index, record) = iterator.next() {
                group.addTask {
                    await preprocessOne(
                        record: record,
                        index: index,
                        corpusSignature: corpusSignature,
                        assetProvider: assetProvider,
                        targetSize: targetSize,
                    )
                }
                inflight += 1
            }

            var out = [PreprocessResult]()
            out.reserveCapacity(records.count)
            var startedGrace = false
            while let next = await group.next() {
                guard let result = next else {
                    // The grace after half the batch ran out: embed what is ready, release the rest.
                    group.cancelAll()
                    break
                }
                out.append(result)
                if !startedGrace, out.count * 2 >= records.count, out.count < records.count {
                    startedGrace = true
                    group.addTask {
                        try? await Task.sleep(for: stragglerGrace)
                        return nil
                    }
                }
                if let (index, record) = iterator.next() {
                    group.addTask {
                        await preprocessOne(
                            record: record,
                            index: index,
                            corpusSignature: corpusSignature,
                            assetProvider: assetProvider,
                            targetSize: targetSize,
                        )
                    }
                }
                if out.count == records.count {
                    group.cancelAll()
                    break
                }
            }
            return out
        }
        let finishedIDs = Set(results.map(\.id))
        let unfinishedIDs = records.map(\.id).filter { !finishedIDs.contains($0) }
        // A photo that straggles twice in one launch is recorded as failed, so a run never circles on it.
        let (deferredIDs, repeatedStragglerIDs) = stragglers.withLock { seen in
            var deferred = [String]()
            var repeated = [String]()
            for id in unfinishedIDs {
                if seen.insert(id).inserted {
                    deferred.append(id)
                } else {
                    repeated.append(id)
                }
            }
            return (deferred, repeated)
        }

        var prepared = [PreparedAsset]()
        var failures = [String: String]()
        for id in repeatedStragglerIDs {
            failures[id] = "Image did not load in time"
        }
        prepared.reserveCapacity(results.count)
        for result in results {
            switch result {
            case .prepared(let asset):
                prepared.append(asset)
            case .failed(let failure):
                failures[failure.id] = failure.reason
            }
        }
        prepared.sort { $0.index < $1.index }

        #if DEBUG
        let stageAMs = milliseconds(since: startedAt)
        let preparedCount = prepared.count
        let failedCount = failures.count
        let thermal = thermalName()
        let deferredCount = deferredIDs.count
        indexCostLog.notice(
            "stageA count=\(records.count, privacy: .public) prepared=\(preparedCount, privacy: .public) failed=\(failedCount, privacy: .public) deferred=\(deferredCount, privacy: .public) ms=\(stageAMs, privacy: .public) thermal=\(thermal, privacy: .public)"
        )
        #endif
        log.debug("[SearchEngineKit] Stage A image decode completed", context: [
            "count": EngineLog.loggableCount(records.count),
            "preparedCount": EngineLog.loggableCount(prepared.count),
            "failedCount": EngineLog.loggableCount(failures.count),
            "durationMs": "\(milliseconds(since: startedAt))",
        ])

        return PreparedBatch(
            assets: prepared.map(\.asset),
            images: prepared.map(\.image),
            failures: failures,
            deferredIDs: deferredIDs,
        )
    }

    private func preprocessOne(record: SearchAssetRow,
                               index: Int,
                               corpusSignature: String,
                               assetProvider: any AssetProvider,
                               targetSize: CGSize) async -> PreprocessResult {
        guard !Task.isCancelled else {
            return .failed(PreprocessFailure(
                id: record.id,
                reason: "Cancelled",
            ))
        }
        guard let image = await assetProvider.image(
            for: record.localIdentifier,
            targetSize: targetSize,
        ) else {
            return .failed(PreprocessFailure(
                id: record.id,
                reason: IndexError.assetUnavailable(localIdentifier: record.localIdentifier).localizedDescription,
            ))
        }
        let updated = SearchAssetRow(
            id: record.id,
            localIdentifier: record.localIdentifier,
            pixelWidth: record.pixelWidth,
            pixelHeight: record.pixelHeight,
            creationDate: record.creationDate,
            modificationDate: record.modificationDate,
            indexedAt: nil,
            corpusSignature: corpusSignature,
            failureReason: nil,
        )
        return .prepared(PreparedAsset(
            index: index,
            asset: updated,
            image: image,
        ))
    }
}

// MARK: - ClaimedBatch

private struct ClaimedBatch: Sendable {
    let records: [SearchAssetRow]
}

// MARK: - PreparedBatch

private struct PreparedBatch: Sendable {
    let assets: [SearchAssetRow]
    let images: [PlatformImage]
    let failures: [String: String]
    /// Claimed assets whose image was not ready within the straggler grace; released back to pending.
    let deferredIDs: [String]
}

// MARK: - PackedBatch

private struct PackedBatch: Sendable {
    let claimed: [SearchAssetRow]
    let assets: [SearchAssetRow]
    let failures: [String: String]
    let packed: ImageBatchInput?
}

// MARK: - EmbeddedBatch

private struct EmbeddedBatch: Sendable {
    let claimed: [SearchAssetRow]
    let documents: [IndexedDocument]
    let failures: [String: String]
}

// MARK: - PreparedAsset

private struct PreparedAsset: Sendable {
    let index: Int
    let asset: SearchAssetRow
    let image: PlatformImage
}

// MARK: - PreprocessResult

private enum PreprocessResult: Sendable {
    case prepared(PreparedAsset)
    case failed(PreprocessFailure)

    var id: String {
        switch self {
        case .prepared(let asset): asset.asset.id
        case .failed(let failure): failure.id
        }
    }
}

// MARK: - PreprocessFailure

private struct PreprocessFailure: Sendable {
    let id: String
    let reason: String
}

// MARK: - ANETiming

private struct ANETiming: Sendable {
    var lastPredictEndNs: UInt64?
    var batchCount = 0
}
