import Foundation
@_spi(PoolCLI) import PoolScheduling
import Synchronization

extension PhotoIndex {
    /// The prefix of every first-index task id, which the app's Info.plist permits as `<prefix>.*`.
    static func firstIndexPrefix(bundle: String) -> String { bundle + ".pool.index" }

    /// `index()`, kept running by the system after the person leaves the app. The system shows `title` and
    /// `subtitle` under the app's name while the index runs; without a subtitle PoolKit shows how far it is,
    /// as "1,200 / 8,000", and keeps it current. The system's progress counts each photo three times, as it
    /// is listed, as the listing is saved and as it is embedded, plus 30 steps for loading the model, so with the
    /// Photos library it moves and knows its end from the first second; the model loads while the library is
    /// listed, unless nothing is left to embed. Call it from something the person did,
    /// such as a button: the system starts such work only for a person's action. The app's Info.plist lists
    /// `$(PRODUCT_BUNDLE_IDENTIFIER).pool.index.*` under `BGTaskSchedulerPermittedIdentifiers`; without it
    /// this throws `.scheduling(.missingInfoPlistEntry)` naming it.
    ///
    /// When the system has no room to start it now, the pass runs as `index()` does, while the app is open.
    /// When the person stops it from the system's progress, or the system takes the time back, the pass
    /// stops after the batches in flight and this throws `.indexing(.cancelled)`; nothing saved is lost,
    /// and the next `index()` goes on from there, as `unfinished` work. While a pass, this one or one it waits
    /// behind, works (lists, loads or gives up on a photo, saves a batch), the system's progress moves every 10 s,
    /// so the system does not take it for stuck. When no pass does any of that for 2 minutes, a model load
    /// included, PoolKit stops it the same way and ends the task as not
    /// finished before the system ends it as stuck and leaves a failure under the app's name. A person who
    /// closes the app in the app switcher ends it without a word to the app: reopening it, a background wake or
    /// the next call goes on.
    ///
    /// A pass the power setting pauses returns with `paused` set and ends the system's task as not finished.
    /// The system then takes its progress away within about a second and shows no failure, so the person is
    /// not told: the app learns of it from `paused` and from `status`, and telling the person is its choice,
    /// for example with a local notification. The work left goes on the next time the app is active, or as soon
    /// as the pause lifts while it is open (`PoolConfig.resumesUnfinishedWork`); with `keepsCurrent` on, a
    /// background wake goes on too.
    @available(iOS 26, *)
    @available(macOS, unavailable)
    @available(visionOS, unavailable)
    @discardableResult
    @concurrent public func indexContinuingInBackground(title: String, subtitle: String? = nil) async throws(PhotoIndexError) -> IndexSummary {
        try await indexContinuingInBackground(title: title, subtitle: subtitle, through: config.continuedProcessing)
    }

    /// `indexContinuingInBackground(title:subtitle:)`, starting with the photos `query` names, as `index(startingWith:)` does.
    @available(iOS 26, *)
    @available(macOS, unavailable)
    @available(visionOS, unavailable)
    @discardableResult
    @concurrent public func indexContinuingInBackground(
        title: String, subtitle: String? = nil, startingWith query: PhotoQuery,
    ) async throws(PhotoIndexError) -> IndexSummary {
        try await starting(with: query) { () async throws(PhotoIndexError) in
            try await indexContinuingInBackground(title: title, subtitle: subtitle, through: config.continuedProcessing)
        }
    }

    /// `indexContinuingInBackground(title:subtitle:)`, embedding only the photos `query`'s filters leave in, as `index(in:)` does.
    @available(iOS 26, *)
    @available(macOS, unavailable)
    @available(visionOS, unavailable)
    @discardableResult
    @concurrent public func indexContinuingInBackground(
        title: String, subtitle: String? = nil, in query: PhotoQuery,
    ) async throws(PhotoIndexError) -> IndexSummary {
        try query.requireJobScope(byPerson: "Indexing a person's photos is not built yet.")
        let filters = query.jobFilters
        if filters == PhotoQuery() {
            return try await indexContinuingInBackground(title: title, subtitle: subtitle, through: config.continuedProcessing)
        }
        var options = config.indexOptions
        options.scopeQuery = filters
        return try await indexContinuingInBackground(title: title, subtitle: subtitle, options: options, through: config.continuedProcessing)
    }

    /// How far a pass is, in no language: "1,200 / 8,000" with the person's own digits and separators.
    static func progressLine(done: Int, of total: Int) -> String {
        "\(done.formatted()) / \(total.formatted())"
    }

    func indexContinuingInBackground(
        title: String, subtitle: String?, options baseOptions: IndexOptions? = nil, through processing: (any ContinuedProcessing)?,
        ticks tick: @escaping @Sendable () async -> Bool = { (try? await Task.sleep(for: .seconds(10))) != nil },
        stoppedAfterQuietTicks quietTicks: Int = 12,
    ) async throws(PhotoIndexError) -> IndexSummary {
        guard let processing, let bundle = processing.bundleIdentifier else {
            if let baseOptions {
                return try await index(options: baseOptions, owner: baseOptions.scopeQuery == nil ? nil : PassOwner(), origin: .app)
            }
            return try await index()
        }
        let request = ContinuedRequest(
            identifier: Self.firstIndexPrefix(bundle: bundle) + "." + UUID().uuidString, title: title, subtitle: subtitle ?? "…")
        let task: any ContinuedTask
        do throws(SchedulingError) {
            task = try await processing.begin(request)
        } catch .missingInfoPlistEntry(let key, let value) {
            throw .scheduling(.missingInfoPlistEntry(key: key, value: value))
        } catch {
            if let baseOptions {
                return try await index(options: baseOptions, owner: baseOptions.scopeQuery == nil ? nil : PassOwner(), origin: .app)
            }
            return try await index()
        }
        var options = baseOptions ?? config.indexOptions
        options.loadsModelWhileListing = true
        let steps = Mutex(IndexSteps())
        let pass = Task { [options] () async -> Result<IndexSummary, PhotoIndexError> in
            do throws(PhotoIndexError) {
                return .success(try await index(
                    options: options, owner: options.scopeQuery == nil ? nil : PassOwner(), time: .continued(task), origin: .app) { status in
                    guard let counts = steps.withLock({ $0.after(status) }) else { return }
                    let line = if case .embedding(let photos, _) = status {
                        Self.progressLine(done: photos.total - photos.remaining, of: photos.total)
                    } else {
                        request.subtitle
                    }
                    // One step more than the pass counts: the work after the embedding still runs, and the system's bar must still move.
                    task.report(completed: counts.completed, total: counts.total + 1, subtitle: subtitle ?? line)
                })
            } catch {
                return .failure(error)
            }
        }
        // The writer stops a running pass on this expiry too; this stops one still waiting for its turn.
        task.onExpiry { pass.cancel() }
        // Quiet counts ticks, not clock time, so a frozen process loses none; a stuck pass may not return, so the task ends first.
        let beats = Task { [writer] () -> Bool in
            var heard = writer.heard, quiet = 0
            while await tick() {
                let now = writer.heard
                quiet = now == heard ? quiet + 1 : 0
                heard = now
                guard quiet < quietTicks else {
                    task.complete(success: false)
                    pass.cancel()
                    return true
                }
                task.beat()
            }
            return false
        }
        let result = await withTaskCancellationHandler { await pass.value } onCancel: { pass.cancel() }
        beats.cancel()
        guard await !beats.value else { return try result.get() }
        // A paused pass left photos to embed: the bar stays where it stood and the task does not end as done.
        let finished = if case .success(let summary) = result, summary.paused == nil { summary } else { IndexSummary?.none }
        if let finished {
            let total = finished.progress.total
            let all = (steps.withLock { $0.after(.embedding(finished.progress, photosPerSecond: 0)) }?.total ?? total) + 1
            task.report(completed: all, total: all, subtitle: subtitle ?? Self.progressLine(done: total, of: total))
        }
        task.complete(success: finished != nil)
        return try result.get()
    }
}
