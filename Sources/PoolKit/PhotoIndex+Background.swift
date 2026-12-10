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
                resume: { [self] time in await resumeUnfinished(time: time) },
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
    /// Background App Refresh is off, and always in the Simulator), so the next launch asks again.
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

    /// Goes on with the text and face reading calls left unfinished, over the photos each named. A wake
    /// reads text only from what is on the device, never fetching from iCloud, and never reads faces;
    /// without `config.faces` nothing can read them, so their entry is dropped, and faces over the whole library are
    /// left to the pass, which reads them. Returns false when a call
    /// was stopped, and then starts none after it.
    @discardableResult
    func resumeUnfinished(time: BackgroundTime) async -> Bool {
        guard config.resumesUnfinishedWork else { return true }
        let work = unfinished
        if let text = work.first(where: { $0.kind == .text }) {
            do throws(PhotoIndexError) {
                _ = try await readText(in: text.scope ?? PhotoQuery(), counts: nil, time: time)
            } catch {
                if error.stopped { return false }
            }
        }
        guard !time.isWake, let faces = work.first(where: { $0.kind == .faces }) else { return true }
        guard config.faces != nil else {
            WorkIntents(directory: config.directory).end(faces)
            return true
        }
        // The pass that ran before this reads them, and the pause and the network rules a call would skip apply there.
        guard !readsInPass(faces) else { return true }
        do throws(PhotoIndexError) {
            _ = try await readFaces(in: faces.scope ?? PhotoQuery())
        } catch {
            return !error.stopped
        }
        return true
    }

    /// Whether a pass reads the faces `work` owes, rather than a face call.
    func readsInPass(_ work: UnfinishedWork) -> Bool {
        work.kind == .faces && work.coversLibrary && passFaces != nil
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
