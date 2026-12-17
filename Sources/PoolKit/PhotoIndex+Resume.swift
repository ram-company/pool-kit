import Foundation
@_spi(PoolCLI) import PoolScheduling
import PoolSearch
import Synchronization

/// Goes on with the work a call left unfinished, one loop per process and index directory. A loop starts when a
/// `PhotoIndex` of that directory is made, trying at once if the app is active, and when a call ends with work left,
/// trying again after a wait. While the app stays active it tries again after each try that leaves work, waiting
/// longer each time nothing was saved. After a pause for power or heat it tries again once the device no longer
/// pauses, should the app still be active then; while it is away it waits for the next activation, which always tries
/// at once. With `keepsCurrent` on it goes on only with a cut pass, which may fetch
/// from iCloud as the activation pass never does, and leaves text and faces to the activation pass, which reads them
/// after its own sync. Work that waits for a change no wait brings (a face model to install, a name the index lacks)
/// waits for the next activation, or for a call that leaves work, never for the clock.
enum Resumption {
    private static let loops = Mutex<[String: Loop]>([:])
    /// The directory whose loop runs the current task: the calls a loop makes do not arm it again.
    @TaskLocal private static var looping: String?
    private static let activations = Mutex<[String: Activation]>([:])

    /// What a loop does next.
    enum Phase: Equatable {
        case waitingForActivation
        case waitingForPauseToLift
        case waitingOut(Duration)
        case running
    }

    /// How a try ended.
    enum Outcome: Equatable {
        case done
        case paused
        case left(progressed: Bool)
        /// Work is left that no try can do until something changes: no wait on the clock helps it.
        case blocked
    }

    /// Who started a loop: a launch tries at once, a call that left work after a wait.
    private enum Start {
        case launch
        case afterCall
    }

    /// A directory's loop, and how it starts again should a call arm it during a try that then finds nothing to do.
    private struct Loop {
        let task: Task<Void, Never>
        var again: Start?
    }

    /// The phase after a try and the attempt the next wait is reckoned from; nil once no owned work is left that a try can do.
    static func next(
        after outcome: Outcome, attempt: Int, active: Bool, backoff: Backoff, using generator: inout some RandomNumberGenerator,
    ) -> (phase: Phase, attempt: Int)? {
        switch outcome {
        case .done: return nil
        case .blocked: return (.waitingForActivation, attempt)
        case .paused: return (active ? .waitingForPauseToLift : .waitingForActivation, attempt)
        case .left(let progressed):
            let attempt = progressed ? 0 : attempt
            guard active else { return (.waitingForActivation, attempt) }
            return (.waitingOut(backoff.delay(attempt: attempt, using: &generator)), attempt + 1)
        }
    }

    /// Why a wait ended.
    private enum Wake {
        case activated
        case waited
        case lifted
        /// A call of the directory ended with work left.
        case called
    }

    /// The one activation observer a directory registers, handing each activation and call to the wait running then;
    /// one that comes while nothing waits is kept for the next wait.
    private final class Activation: Sendable {
        private let state = Mutex<(waiting: CheckedContinuation<Wake, Never>?, missed: Bool, called: Bool, wait: Int)>((nil, false, false, 0))
        private let observation = Mutex<ActivationObservation?>(nil)

        func observe(_ observation: ActivationObservation) {
            self.observation.withLock { $0 = observation }
        }

        func cancel() {
            observation.withLock { $0 }?.cancel()
        }

        /// The next activation, or the wake `other` returns, whichever comes first; `other` returning nil leaves the activation.
        func next(or other: (@Sendable () async -> Wake?)? = nil) async -> Wake {
            let racer = Mutex<Task<Void, Never>?>(nil)
            defer { racer.withLock { $0 }?.cancel() }
            return await withCheckedContinuation { continuation in
                let (kept, wait) = state.withLock { state -> (Wake?, Int) in
                    state.wait += 1
                    // A call kept goes first: it leaves work a try may not have read.
                    let kept: Wake? = state.called ? .called : state.missed ? .activated : nil
                    if kept == .called { state.called = false } else { state.missed = false }
                    if kept == nil { state.waiting = continuation }
                    return (kept, state.wait)
                }
                if let kept { return continuation.resume(returning: kept) }
                guard let other else { return }
                racer.withLock {
                    $0 = Task { [self] in
                        guard let wake = await other() else { return }
                        resume(wake, ifStill: wait)
                    }
                }
            }
        }

        /// Ends the wait running now with `.called`; a call while nothing waits is kept for the next wait, since the try
        /// under way may have read what is unfinished before it.
        func called() {
            state.withLock { state in
                defer { state.waiting = nil }
                if state.waiting == nil { state.called = true }
                return state.waiting
            }?.resume(returning: .called)
        }

        /// Drops an activation kept while the app was found active, which the try about to run answers.
        func forgetMissed() {
            state.withLock { $0.missed = false }
        }

        func activated() {
            state.withLock { state in
                defer { state.waiting = nil }
                if state.waiting == nil { state.missed = true }
                return state.waiting
            }?.resume(returning: .activated)
        }

        private func resume(_ wake: Wake, ifStill wait: Int) {
            state.withLock { state -> CheckedContinuation<Wake, Never>? in
                guard state.wait == wait else { return nil }
                defer { state.waiting = nil }
                return state.waiting
            }?.resume(returning: wake)
        }
    }

    /// Starts `index`'s loop unless one runs: at launch it tries at once if the app is active, and after a call
    /// it tries after a wait. Without a scheduler there is no app to be open, so only a launch tries, once. A loop that
    /// runs is told, so one about to end goes round once more instead.
    static func arm(_ index: PhotoIndex, afterCall: Bool = false) {
        guard !index.unfinished.isEmpty, !afterCall || index.config.scheduler != nil else { return }
        let start = afterCall ? Start.afterCall : .launch
        guard looping != key(index) else { return }
        let running = loops.withLock { loops in
            if var loop = loops[key(index)] {
                // A launch tries sooner than a call, so it wins.
                loop.again = loop.again == .launch ? .launch : start
                loops[key(index)] = loop
                return true
            }
            loops[key(index)] = Loop(task: Task { await $looping.withValue(key(index)) { await run(index, start: start) } })
            return false
        }
        if running { activations.withLock { $0[key(index)] }?.called() }
    }

    /// A try reads what is unfinished afresh: only an arm after this can be one it missed.
    private static func trying(_ key: String) {
        loops.withLock { $0[key]?.again = nil }
    }

    /// Ends `key`'s loop, unless it was armed since its last try began: then it starts again as that arm asked.
    private static func end(_ key: String) -> Start? {
        loops.withLock { loops in
            guard let again = loops[key]?.again else {
                loops[key] = nil
                return nil
            }
            loops[key]?.again = nil
            return again
        }
    }

    /// The loop running for `index`'s directory, for tests to wait on.
    static func task(for index: PhotoIndex) -> Task<Void, Never>? {
        loops.withLock { $0[key(index)]?.task }
    }

    private static func key(_ index: PhotoIndex) -> String {
        index.config.directory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func run(_ index: PhotoIndex, start: Start) async {
        guard let scheduler = index.config.scheduler else {
            repeat {
                trying(key(index))
                _ = await resume(index, scheduler: nil)
            } while end(key(index)) != nil
            return
        }
        let (activation, isNew) = activations.withLock { activations in
            if let activation = activations[key(index)] { return (activation, false) }
            let activation = Activation()
            activations[key(index)] = activation
            return (activation, true)
        }
        if isNew { activation.observe(scheduler.onActivation { activation.activated() }) }
        defer { activations.withLock { $0.removeValue(forKey: key(index)) }?.cancel() }
        var generator = SystemRandomNumberGenerator()
        // Asked once the observer is in place: an activation between the two is kept, never missed.
        var (phase, attempt) = first(after: start, active: await scheduler.isAppActive, using: &generator)
        while true {
            switch phase {
            case .waitingForActivation:
                // A call that left work while the app is open is tried after a wait, as one would be without this loop.
                if await activation.next() == .called {
                    if await scheduler.isAppActive { (phase, attempt) = first(after: .afterCall, active: true, using: &generator) }
                    continue
                }
            case .waitingForPauseToLift:
                let wake = await activation.next { await pauseLifts(for: index) ? .lifted : nil }
                // The pause holds a call's work too.
                if wake == .called { continue }
                // Lifted after the person left: their return tries at once.
                if wake == .lifted, !(await scheduler.isAppActive) {
                    phase = .waitingForActivation
                    continue
                }
            case .waitingOut(let delay):
                let wake = await activation.next { [sleep = index.config.resumeWait] in (try? await sleep(delay)) != nil ? .waited : nil }
                if wake == .called {
                    (phase, attempt) = first(after: .afterCall, active: await scheduler.isAppActive, using: &generator)
                    continue
                }
                // Left while the wait ran: the person's return tries at once.
                if wake == .waited, !(await scheduler.isAppActive) {
                    phase = .waitingForActivation
                    continue
                }
            case .running:
                activation.forgetMissed()
            }
            trying(key(index))
            let outcome = await resume(index, scheduler: scheduler)
            let active = await scheduler.isAppActive
            if let step = next(after: outcome, attempt: attempt, active: active, backoff: .standard, using: &generator) {
                (phase, attempt) = step
            } else if let again = end(key(index)) {
                (phase, attempt) = first(after: again, active: active, using: &generator)
            } else {
                return
            }
        }
    }

    /// Where a loop `start` began goes first, and the attempt its next wait is reckoned from.
    private static func first(after start: Start, active: Bool, using generator: inout some RandomNumberGenerator) -> (phase: Phase, attempt: Int) {
        switch (active, start) {
        case (false, _): (.waitingForActivation, 0)
        case (true, .launch): (.running, 0)
        case (true, .afterCall): (.waitingOut(Backoff.standard.delay(attempt: 0, using: &generator)), 1)
        }
    }

    /// Returns true once the power setting would let a pass of `index` run on the device, false if the watch ends first.
    private static func pauseLifts(for index: PhotoIndex) async -> Bool {
        // Watched before the first look, so a change between the two is not missed.
        let changes = index.config.deviceChanges()
        let pauses = { () async -> Bool in
            let left = await index.storedProgress().map { max(0, $0.total - $0.embedded - $0.failed) } ?? 0
            return await index.powerPause(remaining: left, origin: .poolKit) != nil
        }
        guard await pauses() else { return true }
        for await _ in changes {
            if !(await pauses()) { return true }
        }
        return false
    }

    /// Runs the work this owns and says how it ended.
    private static func resume(_ index: PhotoIndex, scheduler: (any BackgroundScheduler)?) async -> Outcome {
        let maintained = index.keepsCurrent && scheduler?.bundleIdentifier.flatMap { Maintenance.existing(identifier: Maintenance.identifier(bundle: $0)) } != nil
        // With keepsCurrent on, the activation pass reads text and faces; this owns only the pass.
        let owned = { index.unfinished.filter { !maintained || $0.kind == .index }.count }
        let passEntry = index.unfinished.first { $0.kind == .index }
        let ownedBefore = owned()
        guard ownedBefore > 0 else { return .done }
        let before = await index.storedProgress()
        let left = { () async -> Outcome in
            let ownedAfter = owned()
            guard ownedAfter > 0 else { return .done }
            let after = await index.storedProgress()
            let saved = (after.map { $0.embedded + $0.failed } ?? 0) > (before.map { $0.embedded + $0.failed } ?? 0)
            return .left(progressed: saved || ownedAfter < ownedBefore)
        }
        // Started while the app is open: each job's writer asks for the time to finish should the person leave.
        IndexingSignposts.started("Resumption")
        if let passEntry {
            var options = index.config.indexOptions
            if let scope = passEntry.scope, scope.jobFilters != PhotoQuery() {
                options.scopeQuery = scope.jobFilters
            }
            let result: Result<IndexSummary, PhotoIndexError>
            do throws(PhotoIndexError) {
                result = .success(try await index.index(
                    options: options, owner: options.scopeQuery == nil ? nil : PassOwner(), origin: .poolKit))
            } catch {
                result = .failure(error)
            }
            IndexingSignposts.ended("Resumption", result)
            switch result {
            case .success(let summary) where summary.paused != nil: return owned() > 0 ? .paused : .done
            case .success: break
            case .failure: return await left()
            }
        }
        let resumed = maintained ? nil : await index.resumeUnfinished(time: .wrapUp)
        // Paused for power or heat: the loop waits for the pause to lift, as after a paused pass.
        if resumed == .paused { return owned() > 0 ? .paused : .done }
        let outcome = await left()
        return resumed == .blocked && outcome == .left(progressed: false) ? .blocked : outcome
    }
}
