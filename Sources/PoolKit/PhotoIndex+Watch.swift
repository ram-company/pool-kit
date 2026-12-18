import Foundation
@_spi(PoolCLI) public import PoolIndex
import PoolModels
import Synchronization

extension PhotoIndex {
    /// The most matches a watch's inbox keeps; past it the oldest go.
    static let inboxLimit = 500

    /// Watches `text` for new photos. Call it at every launch, before the first pass, with the same `id`, as for
    /// background tasks: the index keeps the watch from the first pass after the first call, and every pass checks the
    /// photos it embedded against every watch it keeps, background wakes included.
    ///
    /// A match is a photo added to the library after the watch was first registered whose image comes as close to
    /// `text` as `sensitivity` asks. Photos already in the library never match, so the first index of a library sends
    /// nothing. Without a recorded added date (before OS 26, in folders) a photo counts as added when a pass after the
    /// first index of its library first finds it, or when it was taken if that is later.
    ///
    /// Every match goes to the watch's inbox (`unreadMatches(for:)`), which keeps the newest 500. When this process
    /// registered `onMatch`, it is called once the pass has let go of the index, with the matches that are unread and
    /// that the person still shares, and they are marked read when it returns. The pass's call returns after the
    /// handlers do, so in a background wake keep `onMatch` short: store or schedule, don't download.
    ///
    /// `onMatch` may see a match twice: a process ended after the handler acted but before the read mark was
    /// saved gives it again on the next pass. Use `WatchMatch.id` to tell.
    ///
    /// Registering an id again replaces its text and sensitivity; the watch keeps its start and its inbox.
    ///
    /// `.strict`, `.standard` and `.loose` need a bar for the config's search model (SigLIP 2's are measured on public images); on a model without one
    /// this throws `.unmeasuredBar` and registers nothing, and `.minimumScore(_:)` works with any model. A config made with
    /// `searchesText: false` has nothing to read `text` with: this throws `.notSupported`.
    public func watch(
        _ id: String, for text: String, sensitivity: WatchSensitivity = .standard, onMatch: (@Sendable ([WatchMatch]) async -> Void)? = nil,
    ) throws(PhotoIndexError) {
        guard config.searchesText else { throw .searchesNoText }
        guard WatchBars.minimumScore(sensitivity, model: config.model) != nil else {
            throw .unmeasuredBar(model: config.model.id)
        }
        watches.register(Watch(id: id, text: text, sensitivity: sensitivity, since: Date()), handler: onMatch)
    }

    /// Stops watching `id` and drops its inbox. While a pass, `readText` or `readFaces` holds the index, in this process
    /// or another, this throws `.index(.indexerRunning)`, which is retryable, and the watch goes on as it was.
    @concurrent public func removeWatch(_ id: String) async throws(PhotoIndexError) {
        try await writer.exclusively(open: opener(.writing)) { store throws(PhotoIndexError) in
            do throws(IndexError) { try store.removeWatch(id) } catch { throw .index(error) }
            // Inside the writer, so no pass saves it again from memory in between.
            watches.unregister(id)
        }
    }

    /// The matches in `id`'s inbox not marked read yet, newest first. As for a search, photos the person no longer
    /// shares leave the index first, with their matches, and while the library cannot say what it shares this
    /// throws that source error.
    @concurrent public func unreadMatches(for id: String) async throws(PhotoIndexError) -> [WatchMatch] {
        let store = try await readable()
        if case .withheld(let reason) = try await keepReadable(reading: store, writing: nil) { throw .source(reason) }
        let unread: [WatchMatch]
        do throws(IndexError) { unread = try store.watchMatches(id, unreadOnly: true) } catch { throw .index(error) }
        let queued = watches.queuedReads
        return try await stillShared(unread.filter { !queued.contains($0.id) })
    }

    /// Marks matches read, so neither `unreadMatches(for:)` nor a handler gives them again. While a pass, `readText` or
    /// `readFaces` holds the index, the marks count at once in this process and are saved as that call ends, or by the
    /// next one when it fails. A process that ends before then gives those matches again.
    @concurrent public func markRead(_ matches: [WatchMatch]) async throws(PhotoIndexError) {
        guard !matches.isEmpty else { return }
        let ids = matches.map(\.id)
        do throws(PhotoIndexError) {
            try await writer.exclusively(open: opener(.writing)) { store throws(PhotoIndexError) in
                do throws(IndexError) { try store.markWatchMatchesRead(ids) } catch { throw .index(error) }
            }
        } catch .index(.indexerRunning) {
            watches.queueReads(ids)
        }
    }

    // MARK: Inside a pass

    var watches: WatchRegistry { WatchRegistry.shared(for: config.directory) }

    /// Before the pass embeds anything, so the photos it embeds wait for the watches registered in this process.
    func saveRegisteredWatches(in store: OpenedIndex) throws(PhotoIndexError) {
        let registered = watches.registered
        if !registered.isEmpty {
            do throws(IndexError) { try store.saveWatches(registered) } catch { throw .index(error) }
        }
        try saveQueuedReads(in: store)
    }

    /// Read marks made while a pass, the text job or the face job held the index.
    func saveQueuedReads(in store: OpenedIndex) throws(PhotoIndexError) {
        let queued = watches.queuedReads
        guard !queued.isEmpty else { return }
        do throws(IndexError) { try store.markWatchMatchesRead(queued.sorted()) } catch { throw .index(error) }
        watches.saved(queued)
    }

    /// Scores every photo waiting for the watches against each stored watch's text, and stores the matches together
    /// with the end of the wait, a page at a time. A pass the power setting paused leaves them waiting, and the model
    /// is asked for the watches' texts only when a photo waits.
    func checkNewPhotosAgainstWatches(in store: OpenedIndex, after summary: IndexSummary) async throws(PhotoIndexError) {
        try saveQueuedReads(in: store)
        // Watches an earlier config stored stay, and so do the photos waiting for them, until one that reads text runs a pass.
        guard summary.paused == nil, config.searchesText else { return }
        let stored: [Watch]
        do throws(IndexError) { stored = try store.watches() } catch { throw .index(error) }
        guard !stored.isEmpty else { return }
        var targets: [(watch: Watch, vector: [Float], bar: Double)]?
        while true {
            if Task.isCancelled { throw .indexing(.cancelled) }
            var waiting: [(rowID: Int64, record: PhotoRecord, firstStored: Date?, vector: [Float]?)]
            do throws(IndexError) { waiting = try store.photosAwaitingWatches(limit: 512, vectors: false) } catch { throw .index(error) }
            guard !waiting.isEmpty else { return }
            // Only a photo added after a watch began can match it: a first index of a library reads no vector and asks
            // the model nothing.
            let earliest = stored.map(\.since).min() ?? .distantFuture
            let mayMatch = waiting.contains { Self.joined($0.record, firstStored: $0.firstStored).map { $0 >= earliest } ?? false }
            if mayMatch {
                // The same page: this writer is the only one that ends a wait.
                do throws(IndexError) { waiting = try store.photosAwaitingWatches(limit: 512, vectors: true) } catch { throw .index(error) }
            }
            if mayMatch, targets == nil { targets = try await watchTargets(stored) }
            let targets = mayMatch ? targets ?? [] : []
            var matches = [(id: String, watch: String, rowID: Int64, score: Double)]()
            for photo in waiting {
                guard let vector = photo.vector.map(Self.unit), let added = Self.joined(photo.record, firstStored: photo.firstStored) else { continue }
                for target in targets where added >= target.watch.since {
                    let score = Self.dot(vector, target.vector)
                    if score >= target.bar { matches.append((UUID().uuidString, target.watch.id, photo.rowID, score)) }
                }
            }
            do throws(IndexError) {
                try store.saveWatchMatches(matches, evaluated: waiting.map(\.rowID), foundAt: Date(), keeping: Self.inboxLimit)
            } catch { throw .index(error) }
        }
    }

    private func watchTargets(_ stored: [Watch]) async throws(PhotoIndexError) -> [(watch: Watch, vector: [Float], bar: Double)] {
        let backend = try model()
        var targets = [(watch: Watch, vector: [Float], bar: Double)]()
        for watch in stored {
            guard let bar = WatchBars.minimumScore(watch.sensitivity, model: config.model) else { continue }
            targets.append((watch, Self.unit(try await backend.embed(text: watch.text)), bar))
        }
        return targets
    }

    /// After a pass has let go of the index: hands each registered handler its unread matches. Matches another call
    /// is handing over are skipped, so callers waiting on one pass deliver each match once.
    func deliverWatchMatches() async {
        for (id, handler) in watches.handlers {
            guard let unread = try? await unreadMatches(for: id) else { continue }
            let claimed = watches.claim(unread)
            guard !claimed.isEmpty else { continue }
            await handler(claimed)
            // A mark that cannot be saved at all leaves the match unread in the inbox; another process delivers it again.
            try? await markRead(claimed)
        }
    }

    /// Of `matches`, those whose photo the person shares now.
    private func stillShared(_ matches: [WatchMatch]) async throws(PhotoIndexError) -> [WatchMatch] {
        guard let source = config.photoLibrary, !matches.isEmpty else { return matches }
        switch await source.readable() {
        case .all: return matches
        case .withheld(let reason): throw .source(reason)
        case .only(let ids): return matches.filter { $0.photo.source != source.id || ids.contains($0.photo.id) }
        }
    }

    /// When the photo joined the library: its added date, else the later of when a listing after its source's first
    /// one stored it and when it was taken.
    static func joined(_ record: PhotoRecord, firstStored: Date?) -> Date? {
        record.addedDate ?? [firstStored, record.creationDate].compactMap(\.self).max()
    }

    private static func unit(_ vector: [Float]) -> [Float] {
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 0 ? vector.map { $0 / norm } : vector
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count else { return 0 }
        return Double(zip(a, b).reduce(0) { $0 + $1.0 * $1.1 })
    }
}

/// The watches and handlers registered in this process for one index directory, and the matches being handed over.
final class WatchRegistry: Sendable {
    private struct State {
        var watches: [String: Watch] = [:]
        var handlers: [String: @Sendable ([WatchMatch]) async -> Void] = [:]
        /// Matches handed to a handler in this process; never handed again by it.
        var delivered: Set<String> = []
        /// Read marks made while a pass or the text job held the index, until one of them saves them.
        var queuedReads: Set<String> = []
    }

    private static let all = Mutex<[String: WatchRegistry]>([:])
    private let state = Mutex(State())

    static func shared(for directory: URL) -> WatchRegistry {
        let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return all.withLock { all in
            if let registry = all[key] { return registry }
            let registry = WatchRegistry()
            all[key] = registry
            return registry
        }
    }

    /// A second registration of an id keeps the first one's start.
    func register(_ watch: Watch, handler: (@Sendable ([WatchMatch]) async -> Void)?) {
        state.withLock { state in
            var watch = watch
            if let since = state.watches[watch.id]?.since { watch.since = since }
            state.watches[watch.id] = watch
            state.handlers[watch.id] = handler
        }
    }

    func unregister(_ id: String) {
        state.withLock { state in
            state.watches[id] = nil
            state.handlers[id] = nil
        }
    }

    var registered: [Watch] { state.withLock { $0.watches.values.sorted { $0.id < $1.id } } }
    var handlers: [(id: String, handler: @Sendable ([WatchMatch]) async -> Void)] {
        state.withLock { $0.handlers.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }
    }

    var queuedReads: Set<String> { state.withLock { $0.queuedReads } }
    func queueReads(_ ids: [String]) { state.withLock { $0.queuedReads.formUnion(ids) } }
    func saved(_ ids: Set<String>) { state.withLock { $0.queuedReads.subtract(ids) } }

    /// The matches no other call has claimed, now claimed by this one.
    func claim(_ matches: [WatchMatch]) -> [WatchMatch] {
        state.withLock { state in matches.filter { state.delivered.insert($0.id).inserted } }
    }
}

/// The similarity a new photo must reach, per model and sensitivity.
enum WatchBars {
    /// The lowest bars at which 90 %, 75 % and 50 % of matches are right, for the text as typed, measured on COCO
    /// val2017's 80 classes on 2026-12-08.
    static let measured: [String: (strict: Double, standard: Double, loose: Double)] = [
        "siglip2": (0.100, 0.085, 0.065),
    ]

    /// Nil for a preset on a model with no measured bar: such a watch finds nothing until the app sets its own score.
    static func minimumScore(_ sensitivity: WatchSensitivity, model: SearchModel) -> Double? {
        switch sensitivity {
        case .minimumScore(let score): return score
        case .strict: return measured[model.id]?.strict
        case .standard: return measured[model.id]?.standard
        case .loose: return measured[model.id]?.loose
        }
    }
}
