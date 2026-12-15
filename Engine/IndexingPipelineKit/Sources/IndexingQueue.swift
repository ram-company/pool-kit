public import Foundation

public actor IndexingQueue<Iterator: IndexableIterator, Store: IndexableItemRowStore, Worker: PipelineWorker>
    where Iterator.Item == Store.Item, Worker.Item == Iterator.Item {

    // MARK: Types

    public typealias Output = Worker.Output

    private struct ActiveDrain {
        let id: UUID
        let task: Task<Void, Never>
    }

    private enum LifecycleState: Equatable {
        case stopped
        case running
        case stopping
    }

    // MARK: Computed Properties

    var isStopping: Bool {
        lifecycleState == .stopping
    }

    private var isStopped: Bool {
        lifecycleState != .running
    }

    // MARK: Properties

    private let iterator: Iterator
    private let store: Store
    private let worker: Worker
    private let gate: (any ProcessingGate)?
    private let resultSink: (@Sendable ([String: Output]) async throws -> Void)?
    private let drainSummarySink: (@Sendable (DrainSummary) async -> Void)?
    private let scopeID: String
    private let processingSignature: String
    private let owner: String
    private let batchSize: Int
    private let leaseDuration: TimeInterval
    private let maxAttempts: Int
    private let backoffBase: TimeInterval
    private let backoffCap: TimeInterval
    private let label: String
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let processingDeadline: Date?
    private let minimumRemainingProcessingTime: TimeInterval

    private var shouldBeRunning = false
    private var lifecycleState = LifecycleState.stopped
    private var stopCompletionWaiters = [CheckedContinuation<Void, Never>]()
    private var redrainRequested = false
    private var activeDrain: ActiveDrain?
    private var pendingTask: Task<Void, Never>?
    private var gateTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?

    // MARK: Lifecycle

    public init(iterator: Iterator,
                store: Store,
                worker: Worker,
                scopeID: String,
                processingSignature: String,
                owner: String,
                label: String,
                gate: (any ProcessingGate)? = nil,
                resultSink: (@Sendable ([String: Output]) async throws -> Void)? = nil,
                drainSummarySink: (@Sendable (DrainSummary) async -> Void)? = nil,
                batchSize: Int = 16,
                leaseDuration: TimeInterval = 5 * 60,
                maxAttempts: Int = 3,
                backoffBase: TimeInterval = 60,
                backoffCap: TimeInterval = 30 * 60,
                processingDeadline: Date? = nil,
                minimumRemainingProcessingTime: TimeInterval = 0,
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.iterator = iterator
        self.store = store
        self.worker = worker
        self.gate = gate
        self.resultSink = resultSink
        self.drainSummarySink = drainSummarySink
        self.scopeID = scopeID
        self.processingSignature = processingSignature
        self.owner = owner
        self.label = label
        self.batchSize = batchSize
        self.leaseDuration = leaseDuration
        self.maxAttempts = maxAttempts
        self.backoffBase = backoffBase
        self.backoffCap = backoffCap
        self.processingDeadline = processingDeadline
        self.minimumRemainingProcessingTime = minimumRemainingProcessingTime
        self.now = now
        self.sleep = sleep
    }

    // MARK: Functions

    public func start() async {
        shouldBeRunning = true
        while isStopping {
            await waitForStopCompletion()
        }
        guard shouldBeRunning else {
            return
        }
        guard isStopped else {
            requestDrain()
            return
        }
        lifecycleState = .running
        observePending()
        observeGate()
        // Start-kick: drain immediately so crash-orphaned leases (expired
        // `.processing` rows) and any existing backlog are picked up without
        // waiting for the first observation emission.
        requestDrain()
    }

    public func stop() async {
        shouldBeRunning = false
        if isStopping {
            await waitForStopCompletion()
            return
        }

        lifecycleState = .stopping
        pendingTask?.cancel()
        pendingTask = nil
        gateTask?.cancel()
        gateTask = nil
        wakeTask?.cancel()
        wakeTask = nil

        let drain = activeDrain
        drain?.task.cancel()
        await drain?.task.value
        clearActiveDrainIfCurrent(id: drain?.id)
        redrainRequested = false
        lifecycleState = .stopped
        let waiters = stopCompletionWaiters
        stopCompletionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    public func drainNow() async {
        guard let drain = requestDrain() else {
            return
        }
        await drain.task.value
    }

    public func waitForCurrentDrain() async {
        await activeDrain?.task.value
    }

    /// Schedules a drain without waiting for the queued work to finish.
    public func scheduleDrain() {
        requestDrain()
    }

    private func waitForStopCompletion() async {
        await withCheckedContinuation { continuation in
            guard isStopping else {
                continuation.resume()
                return
            }
            stopCompletionWaiters.append(continuation)
        }
    }

    private func observePending() {
        pendingTask = Task { [weak self, store, scopeID, processingSignature] in
            let stream = await store.pendingChanges(scopeID: scopeID, processingSignature: processingSignature)
            for await _ in stream {
                guard !Task.isCancelled, let self else {
                    break
                }
                await drainNow()
            }
        }
    }

    private func observeGate() {
        guard let gate else {
            return
        }
        let stream = gate.readinessChanges()
        gateTask = Task { [weak self] in
            for await _ in stream {
                if Task.isCancelled {
                    break
                }
                await self?.drainNow()
            }
        }
    }

    @discardableResult
    private func requestDrain() -> ActiveDrain? {
        guard !isStopped else {
            return nil
        }
        if let activeDrain {
            redrainRequested = true
            return activeDrain
        }

        redrainRequested = false
        let drainID = UUID()
        let task = Task { [weak self] in
            guard let self else {
                return
            }
            await runDrainLoop(id: drainID)
        }
        let drain = ActiveDrain(id: drainID, task: task)
        activeDrain = drain
        return drain
    }

    /// Serializes every drain source through one tracked task. A trigger that
    /// arrives mid-drain requests one more pass and joins the same task, so an
    /// awaiting caller cannot return while an older kick is still processing.
    private func runDrainLoop(id drainID: UUID) async {
        var summary = DrainSummary(label: label, owner: owner, startedAt: now())
        repeat {
            redrainRequested = false
            let end = await drainOnce(into: &summary)
            summary.end = end
            await scheduleBackoffWake()
        } while redrainRequested && !isStopped && !Task.isCancelled
        summary.endedAt = now()
        await report(summary)

        guard activeDrain?.id == drainID else {
            return
        }
        let shouldRestart = redrainRequested && !isStopped
        activeDrain = nil
        if shouldRestart {
            requestDrain()
        }
    }

    private func clearActiveDrainIfCurrent(id drainID: UUID?) {
        guard let drainID, activeDrain?.id == drainID else {
            return
        }
        activeDrain = nil
    }

    private func drainOnce(into summary: inout DrainSummary) async -> DrainSummary.End {
        while !isStopped, !Task.isCancelled {
            if let gate, await !gate.isOpen() {
                return .gateClosed
            }
            guard canStartProcessing() else {
                return .deadline
            }
            guard let claimed = await claimBatch() else {
                return .claimFailed
            }
            if claimed.isEmpty {
                return .idle
            }
            summary.claimed += claimed.count
            guard canStartProcessing() else {
                for row in claimed {
                    await releaseLease(row: row)
                }
                summary.deferred["deadline", default: 0] += claimed.count
                return .deadline
            }
            await processBatch(claimed, into: &summary)
        }
        return .stopped
    }

    /// Only drains that claimed work are reported, so an idle wake stays silent.
    private func report(_ summary: DrainSummary) async {
        guard summary.claimed > 0 else {
            return
        }
        log.info("IndexingQueue: drain finished", context: [
            "label": label,
            "owner": owner,
            "end": summary.end.rawValue,
            "claimed": "\(summary.claimed)",
            "succeeded": "\(summary.succeeded)",
            "failed": "\(summary.failed)",
            "terminalFailed": "\(summary.terminalFailed)",
            "deferred": "\(summary.deferredCount)",
            "deferredReasons": summary.deferred
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ","),
            "durationMs": "\(Int(summary.duration * 1000))",
        ])
        await drainSummarySink?(summary)
    }

    private func canStartProcessing() -> Bool {
        guard let processingDeadline else {
            return true
        }
        return processingDeadline.timeIntervalSince(now()) >= minimumRemainingProcessingTime
    }

    /// `nil` when the store failed, which is not the same as an empty queue.
    private func claimBatch() async -> [ClaimedRow]? {
        let currentDate = now()
        let leaseExpiresAt = currentDate.addingTimeInterval(leaseDuration)
        do {
            return try await store.claimBatch(
                limit: batchSize,
                owner: owner,
                leaseExpiresAt: leaseExpiresAt,
                scopeID: scopeID,
                processingSignature: processingSignature,
                at: currentDate,
            )
        } catch {
            log.error("IndexingQueue: claim failed", context: [
                "label": label,
                "scopeID": scopeID,
                "error": error.localizedDescription,
            ])
            return nil
        }
    }

    private func processBatch(_ claimed: [ClaimedRow], into summary: inout DrainSummary) async {
        let ids = Set(claimed.map(\.id))
        let items: [String: Iterator.Item]
        do {
            items = try await iterator.items(forIDs: ids)
        } catch {
            // Whole-batch lookup failure is transient — release leases, don't burn attempts.
            for row in claimed {
                await releaseLease(row: row)
            }
            summary.deferred["itemLookupFailed", default: 0] += claimed.count
            log.error("IndexingQueue: iterator lookup failed", context: [
                "label": label,
                "error": error.localizedDescription,
            ])
            return
        }

        var processable = [ProcessedItem<Iterator.Item>]()
        processable.reserveCapacity(claimed.count)
        for row in claimed {
            if Task.isCancelled {
                await releaseLease(row: row)
                summary.deferred["cancelled", default: 0] += 1
                continue
            }
            guard let item = items[row.id] else {
                await markFailed(row: row, reason: "item-missing")
                summary.failed += 1
                continue
            }
            processable.append(ProcessedItem(claimed: row, item: item))
        }
        guard !processable.isEmpty else {
            return
        }

        let leaseRenewalTask = makeLeaseRenewalTask(for: processable.map(\.claimed))
        defer { leaseRenewalTask.cancel() }

        let outcomes: [String: PipelineOutcome<Output>]
        do {
            outcomes = try await worker.process(processable)
        } catch is CancellationError {
            for processed in processable {
                await releaseLease(row: processed.claimed)
            }
            summary.deferred["cancelled", default: 0] += processable.count
            return
        } catch {
            // Whole-batch worker failure (e.g. ANE denial) — defer, don't burn attempts.
            for processed in processable {
                await releaseLease(row: processed.claimed)
            }
            summary.deferred["workerFailed", default: 0] += processable.count
            log.error("IndexingQueue: batch worker failed", context: [
                "label": label,
                "error": error.localizedDescription,
            ])
            return
        }

        var successes = [(processed: ProcessedItem<Iterator.Item>, output: Output)]()
        for processed in processable {
            switch outcomes[processed.id] {
            case .success(let output):
                successes.append((processed: processed, output: output))

            case .failure(let reason):
                await markFailed(row: processed.claimed, reason: reason)
                summary.failed += 1

            case .terminalFailure(let reason):
                await markTerminalFailure(row: processed.claimed, reason: reason)
                summary.terminalFailed += 1

            case .recordedTerminalFailure:
                summary.terminalFailed += 1

            case .deferred(let reason):
                await releaseLease(row: processed.claimed)
                summary.deferred[reason, default: 0] += 1

            case nil:
                await markFailed(row: processed.claimed, reason: "worker-no-outcome")
                summary.failed += 1
            }
        }
        if let resultSink, !successes.isEmpty {
            do {
                try await resultSink(Dictionary(uniqueKeysWithValues: successes.map { ($0.processed.id, $0.output) }))
            } catch where Task.isCancelled || isStopped {
                // A stop, like a worker's cancellation, defers the batch instead of burning its attempts; a sink that
                // fails on its own, a cancellation of its own included, is a failure, or the row would be claimed again at once.
                for success in successes {
                    await releaseLease(row: success.processed.claimed)
                }
                summary.deferred["cancelled", default: 0] += successes.count
                return
            } catch {
                for success in successes {
                    await markFailed(row: success.processed.claimed, reason: error.localizedDescription)
                }
                summary.failed += successes.count
                return
            }
        }
        for success in successes {
            await markReady(
                row: success.processed.claimed,
                contentSignature: success.processed.item.contentSignature,
            )
        }
        summary.succeeded += successes.count
    }

    private func markReady(row: ClaimedRow, contentSignature: String) async {
        do {
            try await store.markReady(
                rowID: row.id,
                owner: row.owner,
                contentSignature: contentSignature,
                at: now(),
            )
        } catch {
            log.error("IndexingQueue: markReady failed", context: [
                "label": label,
                "rowID": row.id,
                "error": error.localizedDescription,
            ])
        }
    }

    private func markFailed(row: ClaimedRow, reason: String) async {
        let currentDate = now()
        let attempt = row.attemptCount + 1
        let nextAttemptAt: Date? = attempt < maxAttempts
            ? currentDate.addingTimeInterval(backoff(forAttempt: attempt))
            : nil
        do {
            try await store.markFailed(
                rowID: row.id,
                owner: row.owner,
                reason: reason,
                nextAttemptAt: nextAttemptAt,
                at: currentDate,
            )
        } catch {
            log.error("IndexingQueue: markFailed failed", context: [
                "label": label,
                "rowID": row.id,
                "error": error.localizedDescription,
            ])
        }
    }

    private func markTerminalFailure(row: ClaimedRow, reason: String) async {
        do {
            try await store.markFailed(
                rowID: row.id,
                owner: row.owner,
                reason: reason,
                nextAttemptAt: nil,
                at: now(),
            )
        } catch {
            log.error("IndexingQueue: terminal markFailed failed", context: [
                "label": label,
                "rowID": row.id,
                "error": error.localizedDescription,
            ])
        }
    }

    private func makeLeaseRenewalTask(for rows: [ClaimedRow]) -> Task<Void, Never> {
        let store = store
        let now = now
        let sleep = sleep
        let renewalInterval = max(1, leaseDuration / 3)
        let leaseDuration = leaseDuration
        let label = label
        return Task(priority: .utility) {
            while !Task.isCancelled {
                do {
                    try await sleep(.seconds(renewalInterval))
                } catch {
                    return
                }
                guard !Task.isCancelled else {
                    return
                }
                let currentDate = now()
                let leaseExpiresAt = currentDate.addingTimeInterval(leaseDuration)
                for row in rows {
                    do {
                        try await store.renewLease(
                            rowID: row.id,
                            owner: row.owner,
                            leaseExpiresAt: leaseExpiresAt,
                            at: currentDate,
                        )
                    } catch {
                        log.warning("IndexingQueue: lease renewal failed", context: [
                            "label": label,
                            "rowID": row.id,
                            "error": error.localizedDescription,
                        ])
                    }
                }
            }
        }
    }

    /// Runs outside the caller's cancellation: a drain that is stopped releases its leases, and a cancelled write
    /// would leave the rows leased until the lease expires.
    private func releaseLease(row: ClaimedRow) async {
        let store = store
        let currentDate = now()
        do {
            try await Task { try await store.releaseLease(rowID: row.id, owner: row.owner, at: currentDate) }.value
        } catch {
            log.error("IndexingQueue: lease release failed", context: [
                "label": label,
                "rowID": row.id,
                "error": error.localizedDescription,
            ])
        }
    }

    /// Schedules a single wake at the soonest backed-off `nextAttemptAt` so retries
    /// fire on time — `pendingChanges` alone never re-fires for a future timer.
    private func scheduleBackoffWake() async {
        wakeTask?.cancel()
        wakeTask = nil
        guard !isStopped else {
            return
        }
        let next: Date?
        do {
            next = try await store.earliestNextAttempt(scopeID: scopeID, processingSignature: processingSignature)
        } catch is CancellationError {
            return
        } catch {
            log.error("IndexingQueue: earliestNextAttempt failed", context: [
                "label": label,
                "error": error.localizedDescription,
            ])
            return
        }
        // A stop that came in during the read has already cleared the wake; `stop()` waits for this drain, so the
        // queue cannot have started again meanwhile.
        guard let next, !isStopped else {
            return
        }
        let delay = max(0, next.timeIntervalSince(now()))
        wakeTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(delay))
            if Task.isCancelled {
                return
            }
            await self?.drainNow()
        }
    }

    private nonisolated func backoff(forAttempt attempt: Int) -> TimeInterval {
        let clamped = max(1, attempt)
        return min(backoffBase * pow(2.0, Double(clamped - 1)), backoffCap)
    }
}
