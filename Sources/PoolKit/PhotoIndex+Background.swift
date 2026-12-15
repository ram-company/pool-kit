import Foundation
@_spi(PoolCLI) import PoolScheduling
import PoolSearch

extension PhotoIndex {
    /// Registers the task that keeps the index current, `<bundle id>.pool.maintenance`. Call it once,
    /// before the app finishes launching (in `App.init` or `application(_:didFinishLaunchingWithOptions:)`):
    /// the system launches the app in the background only for tasks registered by then. The app's
    /// Info.plist lists that id under `BGTaskSchedulerPermittedIdentifiers` and `processing` under
    /// `UIBackgroundModes`; a missing entry throws `.scheduling(.missingInfoPlistEntry)` naming it.
    /// Calling it again for the same directory registers nothing more; another directory is refused
    /// (`.scheduling(.registrationRefused)`), since the app has one such task. Where there is no scheduler
    /// (a Mac) it throws `.scheduling(.unavailable)`.
    public func registerBackgroundTasks() throws(PhotoIndexError) {
        let maintenance = try maintenance()
        do throws(SchedulingError) {
            try maintenance.register(
                options: config.indexOptions, hasRemoteStore: config.photoLibrary?.hasRemoteStore ?? false,
                requiresCharging: config.power.requiresCharging,
                run: { [self, maintenance] options, time, progress in
                    do throws(PhotoIndexError) {
                        return .success(try await index(options: options, owner: maintenance, time: time, origin: time.isWake ? .backgroundWake : .poolKit, progress: progress))
                    } catch {
                        return .failure(error)
                    }
                },
                resume: { [self] time in await resumeUnfinished(time: time) != .stopped },
                progress: { [self] in await storedProgress() })
        } catch {
            throw .scheduling(error)
        }
    }

    /// Keeps the index current from the background while on, remembered across launches. On, PoolKit
    /// asks the system for a wake while the device is idle, the first no sooner than 15 minutes from
    /// the call and the next after every wake: a wake first removes what left the library, then indexes
    /// the photos on the device, never downloading from iCloud, and waits for the charger while more than
    /// 500 photos on the device are left; photos only in iCloud do not count. It also brings the index up
    /// to date each time the app becomes active; when the person leaves the app meanwhile, that pass
    /// finishes in the time the system grants or stops before the app is suspended, so the app never
    /// holds the index's lock while suspended. Off, it cancels PoolKit's own request, stops a wake or an
    /// activation pass that runs and returns once that work has ended; the host's own task ids are never
    /// touched. Call `registerBackgroundTasks()` first.
    /// The choice is kept even when the system refuses the request (`.scheduling(.unavailable)` while
    /// Background App Refresh is off, and always in the Simulator), so the next launch asks again. Before the
    /// device's first unlock, while PoolKit's record of the choice cannot be read, it changes nothing and throws `.protectedData`.
    public func setKeepsCurrent(_ on: Bool) async throws(PhotoIndexError) {
        try await maintenance().setKeepsCurrent(on)
    }

    /// Whether the host keeps the index current in the background, with `setKeepsCurrent(_:)`.
    public var keepsCurrent: Bool { backgroundState.optedIn }

    /// What the last background wake did, or nil before the first.
    public var lastBackgroundPass: BackgroundPass? { backgroundState.last }

    /// Read without reserving the app's task for this directory.
    private var backgroundState: (optedIn: Bool, last: BackgroundPass?) {
        if let bundle = config.scheduler?.bundleIdentifier, let maintenance = Maintenance.existing(identifier: Maintenance.identifier(bundle: bundle)),
           maintenance.writer === writer {
            return (maintenance.optedIn, maintenance.last)
        }
        return Maintenance.stored(in: config.directory)
    }

    /// How going on with unfinished calls ended.
    enum ResumeOutcome: Equatable {
        case went
        /// The power setting paused a call: the rest waits for the pause to lift.
        case paused
        /// A call was stopped, and none started after it.
        case stopped
        /// Each call left waits for a change no wait on the clock brings: the face model installed, or what refused it
        /// (`PhotoIndexError.isRetryable` false), such as a name the index lacks or access to the library.
        case blocked
    }

    /// Removes a text or face entry that asks what no job can ever read, and says whether it did: a version that
    /// wrote entries before checking them left such ones, and going on with one fails the same way each time.
    private func retiredAsUnreadable(_ work: UnfinishedWork) -> Bool {
        do throws(PhotoIndexError) {
            let scope = work.scope ?? PhotoQuery()
            switch work.kind {
            case .text: _ = try ReadingRequest.text(in: scope, newest: work.newest)
            case .faces: _ = try ReadingRequest.faces(in: scope, newest: work.newest)
            case .index: break
            }
            return false
        } catch {
            WorkIntents(directory: config.directory).end(work)
            return true
        }
    }

    /// Goes on with the text and face reading calls left unfinished, over the photos each named. A wake
    /// reads text only from what is on the device, never fetching from iCloud, and never reads faces;
    /// without `config.faces` nothing can read them, so their entry is dropped. Faces wait for their model, and the power
    /// setting holds both as it holds a pass: a paused call starts none after it.
    @discardableResult
    func resumeUnfinished(time: BackgroundTime) async -> ResumeOutcome {
        guard config.resumesUnfinishedWork else { return .went }
        let work = unfinished.filter { !retiredAsUnreadable($0) }
        var ends = [ResumeOutcome]()
        if let text = work.first(where: { $0.kind == .text }) {
            let origin: PowerConditions.Origin = time.isWake ? .backgroundWake : .poolKit
            let end = await Self.outcome { () async throws(PhotoIndexError) in
                try await readTextJob(in: text.scope ?? PhotoQuery(), newest: text.newest, counts: nil, time: time, origin: origin).paused
            }
            if end == .paused || end == .stopped { return end }
            ends.append(end)
        }
        if !time.isWake, let faces = work.first(where: { $0.kind == .faces }) {
            if config.faces == nil {
                WorkIntents(directory: config.directory).end(faces)
            } else if config.faces?.isInstalled() != true {
                // Not before the model is there.
                ends.append(.blocked)
            } else {
                // PoolKit's run follows the power setting as a pass does.
                let end = await Self.outcome { () async throws(PhotoIndexError) in
                    try await readFaces(in: faces.scope ?? PhotoQuery(), newest: faces.newest, counts: nil, origin: .poolKit).paused
                }
                if end == .paused || end == .stopped { return end }
                ends.append(end)
            }
        }
        return !ends.isEmpty && ends.allSatisfy { $0 == .blocked } ? .blocked : .went
    }

    /// How one call went on: paused, stopped, blocked by a refusal no wait changes, or went (a failure that may not recur included).
    private static func outcome(of call: () async throws(PhotoIndexError) -> IndexPause?) async -> ResumeOutcome {
        do throws(PhotoIndexError) {
            return try await call() == nil ? .went : .paused
        } catch {
            return error.stopped ? .stopped : error.isRetryable ? .went : .blocked
        }
    }

    func maintenance() throws(PhotoIndexError) -> Maintenance {
        guard let scheduler = config.scheduler, let bundle = scheduler.bundleIdentifier else { throw .scheduling(.unavailable) }
        let maintenance = Maintenance.shared(identifier: Maintenance.identifier(bundle: bundle), scheduler: scheduler, writer: writer)
        // The task id is the app's: registering it for a second directory would end the app.
        guard maintenance.writer === writer else {
            throw .scheduling(.registrationRefused("PoolKit keeps one index current per app, the one in \(maintenance.writer.directory.path)."))
        }
        return maintenance
    }
}
