public import Foundation

public actor IndexingCoordinator<Iterator: IndexableIterator, Store: IndexableItemRowStore>
    where Iterator.Item == Store.Item {

    // MARK: Properties

    private let iterator: Iterator
    private let store: Store
    private let scopeID: String
    private let processingSignature: String
    private let now: @Sendable () -> Date
    private let label: String

    private var observationTask: Task<Void, Never>?

    // MARK: Lifecycle

    public init(iterator: Iterator,
                store: Store,
                scopeID: String,
                processingSignature: String,
                label: String,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.iterator = iterator
        self.store = store
        self.scopeID = scopeID
        self.processingSignature = processingSignature
        self.label = label
        self.now = now
    }

    // MARK: Functions

    public func start() async {
        if let observationTask, !observationTask.isCancelled {
            return
        }

        do {
            if let currentItems = try await iterator.currentItems() {
                await reconcile(items: currentItems)
            }
        } catch is CancellationError {
            return
        } catch {
            log.error("IndexingCoordinator: initial snapshot failed", context: [
                "label": label,
                "scopeID": scopeID,
                "error": error.localizedDescription,
            ])
        }

        observationTask = Task { [weak self] in
            await self?.observe()
        }
    }

    public func stop() {
        observationTask?.cancel()
        observationTask = nil
    }

    private func observe() async {
        for await emitted in iterator.items() {
            if Task.isCancelled {
                return
            }
            await reconcile(items: emitted)
        }
    }

    private func reconcile(items: [Iterator.Item]) async {
        do {
            try await store.reconcile(
                incoming: items,
                scopeID: scopeID,
                processingSignature: processingSignature,
                at: now(),
            )
        } catch is CancellationError {
            return
        } catch {
            log.error("IndexingCoordinator: reconcile failed", context: [
                "label": label,
                "scopeID": scopeID,
                "error": error.localizedDescription,
            ])
        }
    }
}
