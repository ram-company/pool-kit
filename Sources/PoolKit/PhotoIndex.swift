import CoreGraphics
public import Foundation
public import Observation
@_spi(PoolCLI) import PoolCategories
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) public import PoolLicensing
@_spi(PoolCLI) import PoolLicensingURLSession
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) public import PoolSearch
@_spi(PoolCLI) import PoolSearchGrammar
@_spi(PoolCLI) import PoolSearchScan
public import PoolSources
import Synchronization
@_spi(PoolCLI) import PoolPlaces

/// Photo search for an app, built from a `PoolConfig`: `prepare` installs what is missing, `index`
/// runs a pass over the config's photo library, `readText` reads the text in its photos, `search` asks
/// the index. The index file opens at the first pass or search, and nothing else is read until a call
/// needs it. Every write goes through one writer per directory holding the index's lock, a search's own
/// removal of photos the person stopped sharing included; a search reads through a read-only store.
///
/// It is `Observable`: `status` and `modelDownload` say how a pass and an install go. Read them from
/// any actor; a SwiftUI view that reads them redraws when they change, and on iOS 26, macOS 26 and visionOS 26
/// `Observations { photos.status }` is a stream of them. Observers are told on the main thread, so one
/// that reads on the main thread (`Observations` created on the main actor among them) hears every change after its read and always ends at the last value;
/// it may see only the latest of several. Change handlers run on the main thread.
public final class PhotoIndex: Sendable, Observable {
    public let config: PoolConfig
    /// Joins the passes PoolKit starts for this index, apart from the app's own.
    private let ownPasses = PassOwner()
    /// Joins the calls of `listLibrary()`, apart from every pass: a pass never takes a listing's summary for its own.
    let listings = PassOwner()
    /// Searches read through this; it never writes. It opened after the directory's install `generation`.
    private let reader = Mutex<(generation: ModelInstallation.InstallStamp, store: OpenedIndex)?>(nil)
    private let backend = Mutex<ModelBackend?>(nil)
    let writer: IndexWriter
    /// The model folder's installs, shared by every config that names that folder.
    let installation: ModelInstallation
    /// Counts removals of unshared photos, so a search that overlapped one runs again.
    private let removals = Mutex(0)
    /// What a search text can name, read once per revision of the directory's writer (a pass, a text job
    /// or a removal, from any `PhotoIndex`) and per install.
    private let names = Mutex<(read: (Int, ModelInstallation.InstallStamp), interpreter: QueryInterpreter, names: QueryNames)?>(nil)
    /// The interpreter with people, kept until a run, a removal, an install or an edit to the people record.
    let peopleInterpreter = Mutex<(read: (Int, ModelInstallation.InstallStamp, Int), interpreter: QueryInterpreter)?>(nil)

    /// Tells the server, at most once a day, that this app runs on a device, when the config has a publishable key.
    let license: LicenseClient
    /// The thumbnails, loads and prefetches of `PhotoIndex+Pictures`.
    let pictures: Pictures
    /// The image encoder of `embedding(of:)`, apart from a pass's.
    let embeddings = EncoderLease()
    /// Each face model's revision, by source, once a reader of it was loaded: a later run counts what is unread without loading it.
    let faceRevisions = Mutex<[String: String]>([:])

    public convenience init(config: PoolConfig) {
        self.init(
            config: config,
            license: LicenseClient(
                key: config.publishableKey, appID: config.appID, directory: LicenseClient.appDirectory ?? config.directory,
                transport: config.licenseTransport))
    }

    init(config: PoolConfig, license: LicenseClient) {
        self.config = config
        writer = IndexWriter.shared(for: config.directory)
        installation = ModelInstallation.shared(for: config.modelDirectory)
        writer.takeWrapUpTime(from: config.scheduler)
        self.license = license
        config.applyNeuralEngineCompile()
        pictures = Pictures.shared(for: config.directory, store: config.thumbnails, library: config.photoLibrary)
        if config.resumesUnfinishedWork { Resumption.arm(self) }
    }

    /// What the License Check knows, read without sending anything. It never changes what PoolKit does.
    public var licenseStatus: LicenseStatus {
        get async { await license.status }
    }

    /// What the index in the config's directory is doing: the running pass's latest status, from any
    /// `PhotoIndex` of the directory in this process, background passes included. After a pass that
    /// ends well it stays at that pass's last status (`.ready`, or `.paused` when the power setting paused it); after one that fails or is cancelled
    /// it goes back to what it was before. `.idle` until a pass reports in this process, which says
    /// nothing about what the index on disk holds. A call waiting behind another pass reads that pass.
    public var status: IndexStatus { writer.status }

    /// Work a call started and did not finish: cut short by a kill, a crash, a dead battery, a stop or the
    /// power setting. The first time the app is active after a launch, at each later activation while work is
    /// left, and while the app is open after a wait when a call leaves it, or once the heat or Low Power Mode that
    /// paused it lifts, PoolKit goes on with it by itself
    /// (`PoolConfig.resumesUnfinishedWork`, on by default; without a scheduler, as on a Mac, as soon as the
    /// `PhotoIndex` is made); with `keepsCurrent` on, a background wake does too. Either way at most one batch
    /// per encoder is redone. Read from the directory, so it holds across launches.
    public var unfinished: [UnfinishedWork] { WorkIntents(directory: config.directory).all }

    /// Where the last `prepare()` on the config's model directory in this process stands, whichever
    /// `PhotoIndex` ran it.
    public var modelDownload: ModelDownload { installation.download }

    /// Where loading the search model in this process stands: `prepare()` compiles it once per install, and a pass
    /// loads it when it has photos to embed. Each stage has a value of its own; this one is the model's.
    public var modelLoad: ModelLoad { installation.load }

    /// Where finding faces and grouping them into people stands for the config's directory: the last face run in this
    /// process, from any `PhotoIndex` of the directory. Each stage has a value of its own; this one is the faces'.
    public var faces: FaceStatus { writer.faces }

    /// Installs what the config's search model and photo labeler need that is missing into the config's
    /// `modelDirectory`, through the config's downloader; `modelDownload` follows it. Calling it again, or from
    /// another app given the same model directory, fetches nothing that is there. A config without `installMissing`
    /// fetches nothing; every `PhotoIndex` of its model directory in this process still reads the category files
    /// there afresh, and on iOS and visionOS they stay out of backups, as after an install. Calls on one model
    /// directory run one at a time in a process. Across processes (two apps, or an app and its extension) the
    /// standard install holds a lock file there only to finish, after its downloads, since a suspended app must
    /// hold none: two that start the same missing install at once may each fetch a file, and each places it whole.
    /// It compiles the search model for the device, once per install of the app: about 30 s on an iPhone 17 Pro Max,
    /// which the first pass or search would otherwise wait for. The compile starts as soon as the image model's files
    /// are there, beside the rest of the download, and the call returns when both have ended. `modelLoad` follows it; a compile that
    /// fails leaves `modelLoad` at `.failed` without failing the call, and the pass then loads the model as before.
    /// With the standard setup on iOS and visionOS, a call made in the foreground leaves the compile to the first pass,
    /// which embeds on the GPU while it runs: nothing waits for it there, and `modelLoad` never says `.compiling`.
    /// `prepare(progress:)` counts only the bytes.
    /// One cancelled while it waits, for an earlier call or another process,
    /// throws `model.cancelled` and leaves the install incomplete. It runs off the caller's actor, as `index`,
    /// `readText`, `search` and `interpret` do; `registerBackgroundTasks()` and `setKeepsCurrent(_:)` run on the caller's.
    @concurrent public func prepare() async throws(PhotoIndexError) {
        try await prepare { _ in }
    }

    #if compiler(>=6.4) && canImport(Foundation, _version: 5027)
    /// `prepare()`, reporting into `progress` as well: its counts are the bytes of `modelDownload`, with
    /// `totalByteCount` and `completedByteCount` set, and it finishes when the call succeeds. When the
    /// call throws, Foundation counts the subprogress as done once it returns.
    @available(macOS 27, iOS 27, visionOS 27, *)
    @concurrent public func prepare(progress: consuming Subprogress) async throws(PhotoIndexError) {
        let manager = progress.start(totalCount: nil)
        try await prepare { download in
            guard let total = download.totalBytes else { return }
            manager.setCounts { completed, count in
                completed = Int(download.completedBytes)
                count = Int(total)
            }
            manager.totalByteCount = UInt64(total)
            manager.completedByteCount = UInt64(download.completedBytes)
        }
        manager.finish()
    }
    #endif

    private func prepare(report: @escaping @Sendable (ModelDownload) -> Void) async throws(PhotoIndexError) {
        #if os(iOS) || os(visionOS)
        // Also when a later file fails: what was installed before it stays out of backups.
        defer { Set([config.directory, config.modelDirectory]).forEach(StorageProtection.excludeFromBackup(ownedBy:)) }
        #endif
        // The compile starts once the image model's files are placed, beside the rest of the download, or when the install ends.
        let (placed, place) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let compile = Task { [self] () async -> PhotoIndexError? in
            for await _ in placed {
                if await (try? model())?.needsImageEncoderCompile() == true { break }
            }
            do throws(PhotoIndexError) { try await compileModel() } catch { return error }
            return nil
        }
        do throws(PhotoIndexError) {
            if let installMissing = config.installMissing {
                try await installation.install(report: report, network: { [downloader = config.downloader] in downloader.waitingForNetwork() }) { [config] progress throws(PhotoIndexError) in
                    try await installMissing(config.model, config.downloader) { done, total in
                        progress(done, total)
                        place.yield()
                    }
                }
            } else {
                try await installation.install(report: report, nil)
            }
        } catch {
            compile.cancel()
            throw error
        }
        place.finish()
        if let error = await withTaskCancellationHandler(operation: { await compile.value }, onCancel: { compile.cancel() }) { throw error }
    }

    /// The model's first load after an install, which compiles it: done here, so the first pass or search does not wait for it.
    /// Calls on one model directory that overlap share the compile, and each returns when it has ended.
    /// A cold compile runs on in Core ML when the call is cancelled: a call that comes meanwhile waits for it, and the
    /// engine marks it when it ends, so the next call finds it done.
    private func compileModel() async throws(PhotoIndexError) {
        // A model the config cannot run is the error of the pass or search that needs it, as before.
        guard let backend = try? model(), await backend.needsImageEncoderCompile() else { return }
        // An install that failed, or a call that was left, starts no compile.
        if Task.isCancelled { throw .model(.cancelled) }
        let ended = await installation.compiled { [installation] in
            // The compile this call waited to start after may have been the one it asked for.
            guard await backend.needsImageEncoderCompile() else { return }
            installation.loadDid(.started(compiles: true, at: .now))
            do throws(ModelError) {
                try await backend.base.compileImageEncoder()
                installation.loadDid(.finished)
            } catch {
                // Best effort: `modelLoad` says it failed, and the pass loads the model as before, on a GPU stand-in where there is one.
                installation.loadDid(.failed(.lifted(error, installs: backend.installs)))
            }
        }
        if !ended { throw .model(.cancelled) }
    }

    /// Runs one pass over the config's photo library with the config's options, then puts photos into
    /// their auto albums; `status` follows it. With `config.faces` set it then reads the faces of every still but
    /// screenshots, newest first, and groups them into people in the same run, as `faces` reports; a background wake never
    /// does. The power setting pauses that reading as it does the embedding, with `paused` set and the grouping left for
    /// later. While the face model is not installed (`FaceSetup.isInstalled`) or cannot load, the faces stay owed in
    /// `unfinished` and the pass ends well; `faces` reads `.failed` with why only for a model that cannot load; any other face failure fails the call, with every vector already saved. Asked while a pass of the same
    /// directory runs in this process, it joins the pass that starts after that one, which every caller
    /// asking meanwhile shares, so a change the caller saw is never missed; while another process
    /// indexes the directory it throws `IndexError.indexerRunning`. Cancel the task to leave: the call
    /// throws `.indexing(.cancelled)`, and the last caller to leave stops the pass, which writes nothing
    /// more, rolls back what it was writing and returns once the database is let go. Nothing saved is
    /// lost: the next pass resumes from the last saved batch, so it embeds again only the batches that
    /// were in flight, one per encoder. `.ready` is not the end of a pass: it reports the embedding before auto albums, and a
    /// cancel after it still throws, with every vector already saved. Before anything else, photos the person no longer shares leave the
    /// index. With access to selected photos the pass indexes exactly the selection; when the library
    /// changes while it runs (the person edits the selection), it reads the library once more before it returns.
    @discardableResult
    @concurrent public func index() async throws(PhotoIndexError) -> IndexSummary {
        try await index(options: config.indexOptions, origin: .app)
    }

    /// `index()`, starting with the photos `query`'s filters leave in: they are embedded first, newest first, then
    /// every other photo, newest first, so it says where a pass starts and never what it covers. Its texts, order and
    /// paging are not used; a filter by person is refused, and filters that cancel each other out are refused as
    /// `.search(.invalidQuery(…))`. On a first index the Photos library reads the photos its dates, kinds and
    /// favourites name ahead of its listing, up to 4,096 of them, so they are the first to become searchable; a
    /// region counts from the moment the listing, which reads newest first, reaches its photos, and an album, event
    /// or place once the pass has saved them. Asked while a pass of the directory runs, it turns that pass to these
    /// photos from its next page, at most 256 photos on, and then joins the pass after it, as `index()` does.
    /// `IndexOptions.limit` counts in the order. The order lasts until a pass with it ends well, or a later call names
    /// another. From the moment a pass begins with it or turns to it, it is kept with that pass in `unfinished`, so a
    /// pass that goes on after a kill, a stop or a pause, a plain `index()` and PoolKit's own included, starts with the
    /// same photos. To go back to the newest first before then, name every photo: `index(startingWith: PhotoQuery())`.
    @discardableResult
    @concurrent public func index(startingWith query: PhotoQuery) async throws(PhotoIndexError) -> IndexSummary {
        try await starting(with: query) { () async throws(PhotoIndexError) in try await index() }
    }

    /// Runs one pass that lists the library and embeds only the photos `query`'s filters leave in, newest first,
    /// stopping once those photos are embedded instead of continuing through the rest of the library.
    /// Its texts, order and paging are not used; a filter by person is refused, and filters that cancel each other
    /// out are refused as `.search(.invalidQuery(…))`. When `config.faces` is set and `indexOptions.readsFaces` is
    /// true, faces are read for the same photos only. `IndexProgress.isComplete` stays false while photos outside
    /// `query` remain unembedded. Until it ends well, `unfinished` holds an `.index` entry with `scope` set, so
    /// resumption continues only over those photos.
    @discardableResult
    @concurrent public func index(in query: PhotoQuery) async throws(PhotoIndexError) -> IndexSummary {
        try query.requireJobScope(byPerson: "Indexing a person's photos is not built yet.")
        let filters = query.jobFilters
        if filters == PhotoQuery() { return try await index() }
        var options = config.indexOptions
        options.scopeQuery = filters
        return try await index(options: options, owner: PassOwner(), origin: .app)
    }

    /// Runs `pass` with `query` as where the directory's passes start.
    func starting(with query: PhotoQuery, _ pass: () async throws(PhotoIndexError) -> IndexSummary) async throws(PhotoIndexError) -> IndexSummary {
        try query.requireJobScope(byPerson: "Starting with a person's photos is not built yet.")
        writer.start(with: query)
        return try await pass()
    }

    /// Where a pass over `store` starts, asked before each of its pages: the directory's start order, with the names it
    /// filters by settled against the index. Nil while there is none, or while the index does not hold a name yet
    /// (an album before the first listing is saved): the pass then takes the newest, and asks again at its next page.
    /// An order a call has named since the pass wrote `entry` is written into it here, by the pass that owns the entry,
    /// so a kill after the turn goes on with the new order.
    private func startOrder(in store: OpenedIndex, noting entry: UnfinishedWork?, _ noted: NotedStart) -> @Sendable () -> PhotoQuery? {
        let settled = Mutex<(asked: PhotoQuery, listed: Bool, query: PhotoQuery)?>(nil)
        let source = config.photoLibrary?.id
        let intents = WorkIntents(directory: config.directory)
        return { [writer] in
            let asked = writer.startingWith
            if var entry {
                noted.note(asked) { asked in
                    entry.startingWith = asked
                    return intents.begin(entry)
                }
            }
            guard let asked else { return nil }
            // A name may resolve to more once the whole library is listed.
            let listed = source.map { (try? store.listingReach(source: $0)) == .whole } ?? true
            if let known = settled.withLock({ $0 }), known.asked == asked, known.listed == listed { return known.query }
            guard let query = try? store.settled(asked) else { return nil }
            settled.withLock { $0 = (asked, listed, query) }
            return query
        }
    }

    #if compiler(>=6.4) && canImport(Foundation, _version: 5027)
    /// `index()`, reporting into `progress` as well: each photo counts once as the library lists it, once as
    /// the listing is saved and once as it is embedded, 30 steps count the model's load, and one unit more, which only a call that succeeds completes, since auto albums
    /// and a second look at a library that changed come after the embedding. A source that cannot count
    /// its photos ahead counts only the embedding. A first index embeds while its library is still listed: from the
    /// moment it does, only the embedding counts, after the steps counted until then. A second look may raise the
    /// total. When the call throws, Foundation counts the subprogress as done once it returns.
    @available(macOS 27, iOS 27, visionOS 27, *)
    @discardableResult
    @concurrent public func index(progress: consuming Subprogress) async throws(PhotoIndexError) -> IndexSummary {
        let manager = progress.start(totalCount: nil)
        let steps = Mutex(IndexSteps())
        let summary = try await index(options: config.indexOptions, origin: .app) { status in
            guard let counts = steps.withLock({ $0.after(status) }) else { return }
            manager.setCounts { completed, total in
                completed = counts.completed
                total = counts.total + 1
            }
        }
        manager.finish()
        return summary
    }
    #endif

    /// A pass with `options` instead of the config's, through the same writer; passes asked by one `owner`
    /// (this index unless given) coalesce, so different options never share a pass. `time` keeps the app running for it;
    /// `origin` is who started it, which the power setting weighs.
    func index(
        options: IndexOptions, owner: AnyObject? = nil, time: BackgroundTime = .wrapUp, origin: PowerConditions.Origin,
        progress: @escaping IndexWriter.Publish = { _ in },
    ) async throws(PhotoIndexError) -> IndexSummary {
        license.noteUse()
        // A pass cut short with the app open is tried again after a wait; one left by a wake waits for the app.
        defer { if config.resumesUnfinishedWork { Resumption.arm(self, afterCall: true) } }
        // The app's call never joins a pass PoolKit started, which Low Power Mode may pause.
        let passed: Result<IndexSummary, PhotoIndexError>
        do throws(PhotoIndexError) {
            passed = .success(try await run(options: options, owner: owner, time: time, origin: origin, progress: progress))
        } catch {
            passed = .failure(error)
        }
        // Also after a pass whose faces failed: the matches its embedding committed are the app's.
        await deliverWatchMatches()
        return try passed.get()
    }

    private func run(
        options: IndexOptions, owner: AnyObject?, time: BackgroundTime, origin: PowerConditions.Origin, progress: @escaping IndexWriter.Publish,
    ) async throws(PhotoIndexError) -> IndexSummary {
        try await writer.pass(for: owner ?? (origin == .app ? self : ownPasses), time: time, open: opener(.writing), progress: progress) { [self] store, publish in
            let intents = WorkIntents(directory: config.directory)
            let scopeQuery = options.scopeQuery
            // A library-wide pass that was cut goes on where it was asked to start, unless a call has named other photos since.
            if scopeQuery == nil, let stored = intents.all.last(where: { $0.kind == .index && $0.coversLibrary })?.startingWith {
                writer.goOn(with: stored)
            }
            let noted = NotedStart(scopeQuery == nil ? writer.startingWith : nil)
            // keepsCurrent's passes skip iCloud: they write no entry and end a cut pass's only once nothing waits on iCloud.
            let skipsICloud = options.remoteWorkers == 0 && config.indexOptions.remoteWorkers > 0
            let owned: [UnfinishedWork]
            if skipsICloud {
                owned = intents.all.filter { $0.kind == .index && (scopeQuery == nil || $0.scope?.jobFilters == scopeQuery) }
            } else if let scopeQuery {
                // A narrower pass does not downgrade an unfinished library-wide pass.
                if intents.all.contains(where: { $0.kind == .index && $0.coversLibrary }) {
                    owned = []
                } else {
                    let work = UnfinishedWork(kind: .index, scope: scopeQuery, started: .now)
                    intents.begin(work)
                    owned = [work]
                }
            } else {
                let work = UnfinishedWork(kind: .index, startingWith: noted.value, started: .now)
                intents.begin(work)
                owned = [work]
            }
            // Its own entry, or the cut pass's that a pass skipping iCloud goes on with and ends: either way the one a turn is written into.
            let entry = scopeQuery == nil ? owned.first : nil
            let pass = IndexingSignposts.begin("Pass")
            defer { IndexingSignposts.end(pass) }
            do throws(PhotoIndexError) {
                // Read before the listing, so a change during the pass is never missed.
                let revision = config.photoLibrary?.changeRevision
                var summary = try await onePass(store, options: options, origin: origin, publish: publish, noting: entry, noted)
                if summary.paused == nil, config.photoLibrary?.changeRevision != revision {
                    var options = options
                    options.limit = options.limit.map { max(0, $0 - summary.embedded) }
                    // Loaded behind this listing, the model would load again even with nothing new to embed.
                    options.loadsModelWhileListing = false
                    summary = summary.followed(by: try await onePass(store, options: options, origin: origin, publish: publish, noting: entry, noted))
                }
                // Faces once the photos are embedded, in the same run: never in a wake, skipped when `readsFaces` is off.
                let faces = summary.paused == nil && origin != .backgroundWake && options.job.isStills && options.readsFaces ? passFaces : nil
                let faceScope = scopeQuery ?? PhotoQuery()
                let owedFaces = faces.flatMap { _ in owedFacesInPass(intents, scope: faceScope) }
                if summary.paused == nil, !skipsICloud || summary.unavailable == 0 {
                    owned.forEach(intents.end)
                    if scopeQuery == nil { writer.endStart(noted.value) }
                }
                if let pause = summary.paused { IndexingSignposts.paused(pause, left: summary.progress.remaining) }
                if let faces {
                    summary.paused = try await facesInPass(
                        store, setup: faces, scopeQuery: faceScope, owned: owedFaces, network: options.remoteWorkers > 0, origin: origin, publish: publish)
                }
                return .success(summary)
            } catch PhotoIndexError.index(.cancelled) {
                return .failure(.indexing(.cancelled))
            } catch {
                // A scoped pass refused for an unknown album/place/event leaves no entry behind.
                if scopeQuery != nil, !error.isRetryable { owned.forEach(intents.end) }
                return .failure(error)
            }
        }
    }

    /// False with `indexOptions.remoteWorkers` 0: neither a pass nor a text or face job fetches from iCloud.
    var downloadsFromICloud: Bool { config.indexOptions.remoteWorkers > 0 }

    /// Whether a job that read with `network` and left `unreadable` photos is done: a photo only in iCloud waits for
    /// a run that may fetch it, unless the app fetches nothing from there.
    func jobEnds(network: Bool, unreadable: Int) -> Bool { network || !downloadsFromICloud || unreadable == 0 }

    /// The face setup a pass reads faces with after its embedding: the config's, while it has a photo library.
    var passFaces: FaceSetup? { config.photoLibrary == nil ? nil : config.faces }

    private func onePass(
        _ store: OpenedIndex, options: IndexOptions, origin: PowerConditions.Origin, publish: @escaping IndexWriter.Publish,
        noting entry: UnfinishedWork?, _ noted: NotedStart,
    ) async throws(PhotoIndexError) -> IndexSummary {
        if case .withheld(let reason) = try await keepReadable(reading: store, writing: store) { throw .source(reason) }
        var options = options
        options.pause = await powerCheck(origin: origin)
        options.heard = { [writer] in writer.heardWork() }
        if let scopeQuery = options.scopeQuery {
            options.scope = { () throws(IndexError) in try store.settled(scopeQuery) }
            options.startingWith = nil
        } else {
            options.startingWith = startOrder(in: store, noting: entry, noted)
        }
        try saveRegisteredWatches(in: store)
        let indexer = try indexer(on: store)
        let summary = try await following(indexer, publish: publish) { await self.pass(indexer, options: options) }.get()
        await pictures.keepIndexed(in: store)
        try await checkNewPhotosAgainstWatches(in: store, after: summary)
        return summary
    }

    func indexer(on store: OpenedIndex) throws(PhotoIndexError) -> Indexer<PhotoIndexError> {
        Indexer(store: store, embedding: try model(), text: config.textReader, places: PlacesAdapter(base: config.places))
    }

    /// Runs `work` and publishes every status `indexer` reports meanwhile, its last one included.
    func following<T>(_ indexer: Indexer<PhotoIndexError>, publish: @escaping IndexWriter.Publish, _ work: () async -> T) async -> T {
        let heard = Mutex<IndexStatus?>(nil)
        // Watched before the work starts: a watch the task opened later would miss what the pass said first.
        let statuses = indexer.updates
        // A new indexer starts at `.idle`, which says no pass has reported: it is never published.
        let updates = Task {
            for await status in statuses where status != .idle {
                heard.withLock { $0 = status }
                publish(status)
            }
        }
        let result = await work()
        updates.cancel()
        await updates.value
        let last = indexer.status
        if last != .idle, heard.withLock({ $0 != last }) { publish(last) }
        return result
    }

    /// Reads the text in the index's photos with the config's text reader, so `PhotoQuery.words` finds
    /// them, `hybrid` ranks by them and so does `search(text:limit:)` from then on; `status` follows it as `.readingText`, then `.ready`. It reads the
    /// stills the index holds that `query`'s filters leave in (every one by default; `kinds`, dates, albums
    /// and the rest narrow it, and its texts, order and paging are not used) and whose text is unread, so
    /// call it after `index()`; a photo is read once, and again after an edit. Videos are not read. It
    /// reads the config's photo library only: a query whose `sources` leave that library out is refused.
    /// A photo that cannot be loaded large enough to read now, such as one only in iCloud that the
    /// library does not fetch, counts as `unreadable` and waits for the next call.
    ///
    /// It goes through the same writer as `index()`: asked while a pass or another text job of the
    /// directory runs in this process, it waits for its turn, and while another process indexes the
    /// directory it throws `IndexError.indexerRunning`. Cancel the task to leave: the call throws
    /// `.indexing(.cancelled)`, the text saved so far stays, and the next call reads the rest. Unread photos
    /// are read a run of the newest 1,000 at a time, newest run first: inside a run the photos on the device first, newest
    /// first, then the photos only in iCloud, those most likely to hold text first (scored once from their search
    /// vectors, when the index holds them). As before a
    /// pass, photos the person no longer shares leave the index first. A filter by person is refused.
    /// When `config.power` pauses it (by default only when the device is seriously hot), the call returns with the text
    /// read so far and `paused` set, `status` says `.paused`, and the job stays in `unfinished` for later.
    @discardableResult
    @concurrent public func readText(in query: PhotoQuery = PhotoQuery()) async throws(PhotoIndexError) -> TextSummary {
        try await readText(in: query, counts: nil)
    }

    /// `readText(in:)` over only the `newest` stills of those `query` leaves in, by date, read or not: a later call with
    /// a larger `newest` reads only those not read yet. Inside them the order is `readText(in:)`'s. A `newest` below 1 is
    /// refused as `.search(.invalidQuery(.limitOutOfRange))`. Until it ends well, `unfinished` holds a `.text` entry
    /// with `query` and `newest`, so a job that goes on later reads the newest `newest` again, counted when it starts.
    /// A call that is refused for what it asks changes nothing there.
    @discardableResult
    @concurrent public func readText(in query: PhotoQuery = PhotoQuery(), newest: Int) async throws(PhotoIndexError) -> TextSummary {
        try await readText(in: query, newest: newest, counts: nil)
    }

    #if compiler(>=6.4) && canImport(Foundation, _version: 5027)
    /// `readText(in:)`, reporting into `progress` as well: its counts are the photos read of those
    /// the job found unread when it began, and it finishes when the call succeeds. Photos that could not
    /// be loaded are not counted as read. When the call throws, Foundation counts the subprogress as done once it returns.
    @available(macOS 27, iOS 27, visionOS 27, *)
    @discardableResult
    @concurrent public func readText(in query: PhotoQuery = PhotoQuery(), progress: consuming Subprogress) async throws(PhotoIndexError) -> TextSummary {
        let manager = progress.start(totalCount: nil)
        let summary = try await readText(in: query) { read, unread in
            guard unread > 0 else { return }
            manager.setCounts { completed, total in
                completed = min(read, unread)
                total = unread
            }
        }
        manager.finish()
        return summary
    }
    #endif

    /// The text job in its own run of the writer: a call may name other photos than the one before, so none joins another.
    /// Inside a wake it reads only what is on the device. The power setting is asked before each photo, as for a pass
    /// `origin` started: a pause ends the job with what it read, and the job stays owed.
    func readText(
        in query: PhotoQuery, newest: Int? = nil, counts: (@Sendable (_ read: Int, _ unread: Int) -> Void)?, time: BackgroundTime = .wrapUp,
        origin: PowerConditions.Origin = .app,
    ) async throws(PhotoIndexError) -> TextSummary {
        try await readTextJob(in: query, newest: newest, counts: counts, time: time, origin: origin).summary
    }

    /// `readText(in:newest:counts:time:origin:)`, saying why the power setting stopped it, if it did.
    func readTextJob(
        in query: PhotoQuery, newest: Int? = nil, counts: (@Sendable (_ read: Int, _ unread: Int) -> Void)?, time: BackgroundTime,
        origin: PowerConditions.Origin,
    ) async throws(PhotoIndexError) -> (summary: TextSummary, paused: IndexPause?) {
        let request = try ReadingRequest.text(in: query, newest: newest)
        license.noteUse()
        defer { if config.resumesUnfinishedWork { Resumption.arm(self, afterCall: true) } }
        let network = !time.isWake && downloadsFromICloud
        return try await writer.pass(for: nil, time: time, open: opener(.writing), progress: { _ in }) { [self] store, publish in
            let intents = WorkIntents(directory: config.directory)
            let job = IndexingSignposts.begin("Read text")
            defer { IndexingSignposts.end(job) }
            do throws(PhotoIndexError) {
                // Every refusal comes before the entry is written: a call that is refused leaves the unfinished job as it was asked.
                if case .withheld(let reason) = try await keepReadable(reading: store, writing: store) { throw .source(reason) }
                guard let source = config.photoLibrary else { return .success((TextSummary(read: 0, withText: 0, unreadable: 0, duration: .zero), nil)) }
                // The job lists nothing: without this, a source that refuses would read as photos that cannot be loaded.
                do throws(SourceError) { try source.requireAccess() } catch { throw .source(error) }
                let scope = try request.scope(in: store, of: source)
                let intent = request.begin(in: intents)
                let pause = await powerCheck(origin: origin)
                let (summary, paused) = try await readText(
                    store, source, scope: scope, newest: request.newest, counts: counts, network: network, pause: pause, publish: publish)
                // Without the network, photos only in iCloud are left unread: the job stays for an opening that may fetch them.
                if let intent, paused == nil, jobEnds(network: network, unreadable: summary.unreadable) { intents.end(intent) }
                return .success((summary, paused))
            } catch PhotoIndexError.index(.cancelled) {
                return .failure(.indexing(.cancelled))
            } catch {
                // A read that a stop interrupts fails as a storage error: whatever was thrown on the way out, the job was cancelled.
                return .failure(Task.isCancelled ? .indexing(.cancelled) : error)
            }
        }
    }

    private func readText(
        _ store: OpenedIndex, _ source: any AssetSource, scope: PhotoQuery, newest: Int?,
        counts: (@Sendable (_ read: Int, _ unread: Int) -> Void)?, network: Bool,
        pause: @escaping @Sendable (_ remaining: Int) -> IndexPause?, publish: @escaping IndexWriter.Publish,
    ) async throws(PhotoIndexError) -> (summary: TextSummary, paused: IndexPause?) {
        let unread: Int, oldest: PendingCursor?
        do throws(IndexError) {
            if let newest, let scoped = Indexer<PhotoIndexError>.scope(scope, to: source) {
                oldest = try Indexer<PhotoIndexError>.oldest(ofNewest: newest, in: scoped, store)
            } else {
                oldest = nil
            }
            unread = counts == nil ? 0 : try Self.unreadText(in: scope, through: oldest, of: source, store)
        } catch {
            throw .index(error)
        }
        let indexer = try indexer(on: store)
        publish(.readingText(read: 0, withText: 0))
        let report = { @Sendable (status: IndexStatus) in
            publish(status)
            if case .readingText(let read, _) = status { counts?(read, unread) }
        }
        // A photo at reading size is far larger than at the model's: no more in flight than a pass loads at once.
        let width = config.indexOptions.localWorkers
        // Photos only in iCloud go in the order of how likely they are to hold text.
        let likely: Likely = { [self] candidates in await likelyScores(store, scope: scope, candidates: candidates, prompts: LikelyOrder.text) }
        let result = await following(indexer, publish: report) { () async -> Result<(summary: TextSummary, paused: IndexPause?), PhotoIndexError> in
            do throws(IndexingError<PhotoIndexError>) {
                return .success(try await indexer.readText(
                    source: source, query: scope, width: width, network: network, pause: pause, likely: likely, through: oldest))
            } catch {
                return .failure(PhotoIndexError(error))
            }
        }
        let (summary, paused) = try result.get()
        try saveQueuedReads(in: store)
        do throws(IndexError) {
            let progress = try store.progress()
            if let paused {
                let left = (try? Self.unreadText(in: scope, through: oldest, of: source, store)) ?? 0
                IndexingSignposts.paused(paused, left: left)
                publish(.paused(paused, progress))
            } else {
                publish(.ready(progress))
            }
        } catch {
            throw .index(error)
        }
        return (summary, paused)
    }

    /// How many stills of `scope`, at `oldest` or newer, the text job has left to read, counted by the pages it reads.
    private static func unreadText(
        in scope: PhotoQuery, through oldest: PendingCursor?, of source: any AssetSource, _ store: OpenedIndex,
    ) throws(IndexError) -> Int {
        guard let scoped = Indexer<PhotoIndexError>.scope(scope, to: source) else { return 0 }
        return try Indexer<PhotoIndexError>.count(through: oldest, in: scoped) { cursor throws(IndexError) in
            try store.pendingTextNewestFirst(scoped, after: cursor, limit: 1024)
        }
    }

    /// What the index holds, read from the directory: it does not wait for a pass of this process to report,
    /// as `status` does, so an app can tell at launch whether the library was indexed before. An index not made
    /// yet holds nothing, and one a newer PoolKit must migrate is migrated first.
    @concurrent public func progress() async throws(PhotoIndexError) -> IndexProgress {
        let store = try await readable()
        do throws(IndexError) { return try store.progress() } catch { throw .index(error) }
    }

    /// The index's progress, read without making, migrating or writing it; nil while there is no index to read.
    func storedProgress() async -> IndexProgress? {
        if let open = currentReader() { return try? open.progress() }
        return try? opener(.reading)().progress()
    }

    /// The photos that match `query`, best first. Only photos the person shares now take part: before
    /// the query is resolved, photos that left their selection leave the index, so none can be a
    /// `similarTo` photo or count in totals, pages, coverage or names. While the library cannot say
    /// what it shares (access denied, restricted, not asked, or unavailable) this throws that
    /// source error instead of showing its photos, as `index()` does; while a pass holds the index and photos have left
    /// the selection, it throws `index.indexer_running`.
    @concurrent public func search(_ query: PhotoQuery) async throws(PhotoIndexError) -> SearchResults {
        try await results(for: query, byWordsWhenRead: false)
    }

    /// `byWordsWhenRead`: rank by words too when the index holds read text, decided once the photos shared now are settled.
    private func results(for query: PhotoQuery, byWordsWhenRead: Bool) async throws(PhotoIndexError) -> SearchResults {
        try await amongShared { [self] store async throws(PhotoIndexError) in
            // Made once the index is open, so an index that cannot be read is the error, before a model that cannot be made.
            let search = Search<PhotoIndexError>(
                index: StoreAdapter(store: store), people: IndexPeople(store: store, config: config), model: config.model, backend: try model(),
                isIndexing: { [writer] in writer.isWriting })
            do throws(SearchError<PhotoIndexError>) {
                return try await search.results(for: byWordsWhenRead ? search.rankedByWordsWhenRead(query) : query)
            } catch {
                throw PhotoIndexError(error)
            }
        } holdsOnly: { results, source, ids in
            // A photo that left mid-search may have ranked or counted, not only been shown.
            results.matches.allSatisfy { $0.photo.source != source || ids.contains($0.photo.id) }
        }
    }

    /// Where and when every located photo of the library was taken, newest first, in one call and with no limit: what
    /// a map or a timeline of everywhere the person has been needs. It reads the photos the index has listed, with or
    /// without a vector, so it answers during a first pass with what is listed so far, and never touches the model.
    /// `query`'s filters narrow it as they narrow a search (dates, regions, kinds, favourites, albums, words, people),
    /// and filters that cannot be read are refused as `.search(.invalidQuery(…))`. What ranks or pages a search is not
    /// used: texts, `similarTo`, excluded texts, a minimum score, `distinct`, the order, the limit and the offset. As
    /// for a search, only photos the person shares now take part.
    @concurrent public func locations(in query: PhotoQuery = PhotoQuery()) async throws(PhotoIndexError) -> [PhotoLocation] {
        try await amongShared { [config] store async throws(PhotoIndexError) in
            do throws(SearchError<PhotoIndexError>) {
                return try Search<PhotoIndexError>.locations(
                    for: query, in: StoreAdapter(store: store), people: IndexPeople(store: store, config: config))
            } catch {
                throw PhotoIndexError(error)
            }
        } holdsOnly: { located, source, ids in
            located.allSatisfy { $0.source != source || ids.contains($0.id) }
        }
    }

    /// Runs `read` over only the photos the person shares now: those that left their selection leave the index first,
    /// and when more leave while it reads, it reads once more. `holdsOnly` says whether what was read names none of
    /// the library's photos outside `ids`, the ones shared when it ended.
    private func amongShared<T: Sendable>(
        _ read: (OpenedIndex) async throws(PhotoIndexError) -> T, holdsOnly: (T, _ source: String, _ ids: Set<String>) -> Bool,
    ) async throws(PhotoIndexError) -> T {
        license.noteUse()
        let store = try await readable()
        // Twice at most: photos that left the selection while it read go, and it reads once more.
        for _ in 0..<2 {
            let removalsBefore = removals.withLock { $0 }
            let scoped = try await keepReadable(reading: store, writing: nil)
            if case .withheld(let reason) = scoped { throw .source(reason) }
            let ownRemovals = scoped == .removed ? 1 : 0
            let value = try await read(store)
            guard let source = config.photoLibrary else { return value }
            switch await source.readable() {
            case .all: return value
            case .withheld(let reason): throw .source(reason)
            case .only(let ids):
                let held: Set<String>
                do throws(IndexError) { held = try store.photoIDs(source: source.id) } catch { throw .index(error) }
                if held.isSubset(of: ids), removals.withLock({ $0 }) == removalsBefore + ownRemovals, holdsOnly(value, source.id, ids) { return value }
            }
        }
        throw .source(.unreadable("The photos the person shares kept changing while the search ran."))
    }

    /// The photos that show `text`, best first, up to `limit`, while indexing is still under way too.
    /// Blank text is refused as an empty query. Until `readText` has found text in a photo it ranks by
    /// what the photos show alone; from then on by that and the words in them together, as a query with
    /// `hybrid` does, so a search for "invoice" also finds the photo the word is written in. A `Match`
    /// that words helped order carries `fusion`, and `score` stays the image's similarity, so scores are
    /// then not in order; `filterCoverage` says how many photos are still unread. For the ranking by
    /// meaning alone, search a `PhotoQuery` with `texts`.
    @concurrent public func search(text: String, limit: Int = 50) async throws(PhotoIndexError) -> SearchResults {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .search(.invalidQuery(.empty)) }
        var query = PhotoQuery()
        query.texts = [text]
        query.limit = limit
        query.allowPartial = true
        return try await results(for: query, byWordsWhenRead: true)
    }

    /// The text `readText` read from `photo`: nil while its text is unread or the index does not hold
    /// the photo, and empty when it shows none. As for a search, photos the person no longer shares
    /// leave the index first, and one they stop sharing while this reads gives nil; while the library
    /// cannot say what it shares this throws that source error.
    @concurrent public func text(of photo: PhotoRecord) async throws(PhotoIndexError) -> String? {
        try await stored(of: photo) { store throws(IndexError) in try store.text(of: photo.id) }
    }

    /// What `read` finds in the index for `photo`, as a search would see it: nil once the person no longer shares it.
    func stored<Value>(of photo: PhotoRecord, _ read: (OpenedIndex) throws(IndexError) -> Value?) async throws(PhotoIndexError) -> Value? {
        let store = try await readable()
        if case .withheld(let reason) = try await keepReadable(reading: store, writing: nil) { throw .source(reason) }
        let held: PhotoRecord?, value: Value?
        do throws(IndexError) { (held, value) = (try store.records(ids: [photo.id]).first, try read(store)) } catch { throw .index(error) }
        guard let source = config.photoLibrary, held?.source == source.id else { return value }
        switch await source.readable() {
        case .all: return value
        case .withheld(let reason): throw .source(reason)
        case .only(let ids): return ids.contains(photo.id) ? value : nil
        }
    }

    private func pass(_ indexer: Indexer<PhotoIndexError>, options: IndexOptions) async -> Result<IndexSummary, PhotoIndexError> {
        let sources = [config.photoLibrary].compactMap(\.self)
        do throws(IndexingError<PhotoIndexError>) {
            let summary = try await indexer.update(sources: sources, options: options)
            // Categories wait for a pass the power setting lets run, as the embedding does.
            if case .stills = options.job, summary.paused == nil {
                let screenshots: (any CategoryLabeling)?
                do throws(ModelError) { screenshots = try config.makeScreenshotLabeler(config.model) } catch { return .failure(.lifted(error, installs: installs)) }
                _ = try await indexer.labelCategories(screenshots: screenshots, photoHead: config.makePhotoLabeler(), heard: options.heard)
            }
            return .success(summary)
        } catch {
            return .failure(PhotoIndexError(error))
        }
    }

    /// What `keepReadable` did.
    enum Scoping: Equatable {
        case unchanged, removed
        case withheld(SourceError)
    }

    /// Deletes the config's library photos that the person no longer shares, through `writing` when the
    /// caller holds the index and through the writer otherwise. Says when the library cannot say what it
    /// shares, and throws `indexerRunning` when photos must go while another writer holds the index.
    func keepReadable(reading store: OpenedIndex, writing: OpenedIndex?) async throws(PhotoIndexError) -> Scoping {
        guard let source = config.photoLibrary else { return .unchanged }
        let ids: Set<String>
        // A pass asks with the index's lock held, and PhotoKit's answer under selected-photos access does not look at cancellation.
        guard let readable = await Indexer<PhotoIndexError>.unlessCancelled({ await source.readable() }) else { throw .indexing(.cancelled) }
        switch readable {
        case .all: return .unchanged
        case .withheld(let reason): return .withheld(reason)
        case .only(let readable): ids = readable
        }
        let unshared = { () throws(PhotoIndexError) -> Bool in
            do throws(IndexError) { return try !store.photoIDs(source: source.id).isSubset(of: ids) } catch { throw .index(error) }
        }
        guard try unshared() else { return .unchanged }
        let remove = { (writable: OpenedIndex) throws(PhotoIndexError) -> Scoping in
            let removed: Int
            do throws(IndexError) { removed = try writable.keepOnly(ids, source: source.id) } catch { throw .index(error) }
            guard removed > 0 else { return .unchanged }
            self.removals.withLock { $0 += 1 }
            self.writer.noteChange()
            return .removed
        }
        if let writing { return try remove(writing) }
        do throws(PhotoIndexError) {
            return try await writer.exclusively(open: opener(.writing)) { writable throws(PhotoIndexError) in try remove(writable) }
        } catch {
            // Another search may have just removed the same photos.
            guard case .index(.indexerRunning) = error, try !unshared() else { throw error }
            return .unchanged
        }
    }

    func opener(_ access: IndexAccess) -> IndexWriter.Open {
        { [config] () throws(IndexError) -> OpenedIndex in try config.openIndex(config.model.signature, config.people, access) }
    }

    /// The interpreter for what the index can name now, read again after a pass or a removal. As for a search, photos
    /// the person no longer shares leave first, so none lends its place a name.
    func readNames() async throws(PhotoIndexError) -> (interpreter: QueryInterpreter, names: QueryNames, read: (Int, ModelInstallation.InstallStamp)) {
        license.noteUse()
        // Read before the store is chosen, so names read from a store an install has replaced are never taken as current.
        let generation = installation.generation
        let store = try await readable()
        if case .withheld(let reason) = try await keepReadable(reading: store, writing: nil) { throw .source(reason) }
        let stamp = (writer.revision, generation)
        if let cached = names.withLock({ $0 }), cached.read == stamp { return (cached.interpreter, cached.names, stamp) }
        let read: QueryNames
        do throws(IndexError) { read = try store.queryNames() } catch { throw .index(error) }
        let interpreter = QueryInterpreter(vocabulary: QueryVocabulary(read))
        names.withLock { $0 = (stamp, interpreter, read) }
        return (interpreter, read, stamp)
    }

    /// The index for reading. One that does not exist yet or waits for a migration is made or migrated
    /// by the writer first; while a pass holds it, the pass has done that.
    func readable() async throws(PhotoIndexError) -> OpenedIndex {
        // Read before opening, so an install that ends meanwhile is never taken as read.
        let generation = installation.generation
        if let open = currentReader() { return open }
        let open: OpenedIndex
        do throws(IndexError) {
            open = try opener(.reading)()
        } catch {
            if case .newerIndex = error { throw .index(error) }
            var busy: PhotoIndexError?
            do throws(PhotoIndexError) {
                try await writer.exclusively(open: opener(.writing)) { _ throws(PhotoIndexError) in }
            } catch .index(.indexerRunning(let pid)) {
                // Another writer is making or migrating it now.
                busy = .index(.indexerRunning(pid: pid))
            }
            do throws(IndexError) { open = try opener(.reading)() } catch { throw busy ?? StorageProtection.deferral(error, at: writer.database) }
        }
        return reader.withLock { reader in
            if let reader, reader.generation == generation { return reader.store }
            reader = (generation, open)
            return open
        }
    }

    /// The reader, unless an install of the directory has ended since it opened: the index reads the
    /// installed category names when it opens.
    private func currentReader() -> OpenedIndex? {
        let generation = installation.generation
        return reader.withLock { reader in reader.flatMap { $0.generation == generation ? $0.store : nil } }
    }

    private var installs: Bool { config.installMissing != nil }

    func model() throws(PhotoIndexError) -> ModelBackend {
        try backend.withLock { backend throws(PhotoIndexError) in
            if let backend { return backend }
            do throws(ModelError) {
                let made = ModelBackend(
                    base: try config.makeEmbedding(config.model), installs: installs, searchesText: config.searchesText, loads: installation)
                backend = made
                return made
            } catch {
                throw .lifted(error, installs: installs)
            }
        }
    }
}

final class PassOwner: Sendable { }

/// The config's model, with its errors as the facade's.
struct ModelBackend: EmbeddingBackend {
    let base: any EmbeddingBackend<ModelError>
    /// Whether the config has an installer, which decides what missing files mean.
    let installs: Bool
    /// Whether the config's model reads text; one that does not refuses every text here, where they all pass.
    let searchesText: Bool
    /// Told of every image-encoder load, a pass's, an embeddings call's or `prepare()`'s compile, as it starts and ends.
    var loads: ModelInstallation?
    /// The passes' encoder load under way, which a pass after one stopped during it takes over.
    let passLoad = EncoderLoad()

    var imageSide: CGFloat { base.imageSide }
    var encoderOrder: [ComputeUnits] { base.encoderOrder }

    func imageEncoders(count: Int) async throws(PhotoIndexError) -> [any ImageEncoding<PhotoIndexError>] {
        try await passLoad.encoders(count: count) { await loadEncoders(count: count) }
    }

    private func loadEncoders(count: Int) async -> Result<[any ImageEncoding<PhotoIndexError>], PhotoIndexError> {
        do throws(PhotoIndexError) {
            return .success(try await reported { () throws(ModelError) in
                try await base.imageEncoders(count: count).map { Encoder(base: $0, installs: installs) }
            })
        } catch {
            return .failure(error)
        }
    }

    func imageEncoder(_ units: ComputeUnits) async throws(PhotoIndexError) -> any ImageEncoding<PhotoIndexError> {
        try await reported { () throws(ModelError) in Encoder(base: try await base.imageEncoder(units), installs: installs) }
    }

    /// A load, told to `loads` as it starts and ends: whether it compiles is asked first, since a load that did is marked.
    private func reported<T>(_ load: () async throws(ModelError) -> T) async throws(PhotoIndexError) -> T {
        loads?.loadDid(.started(compiles: loads == nil ? false : await base.needsImageEncoderCompile(), at: .now))
        do throws(ModelError) {
            let loaded = try await load()
            loads?.loadDid(.finished)
            return loaded
        } catch {
            let lifted = PhotoIndexError.lifted(error, installs: installs)
            loads?.loadDid(Task.isCancelled || error == .cancelled ? .cancelled : .failed(lifted))
            throw lifted
        }
    }

    func embed(text: String) async throws(PhotoIndexError) -> [Float] {
        guard searchesText else { throw .searchesNoText }
        do throws(ModelError) { return try await base.embed(text: text) } catch { throw .lifted(error, installs: installs) }
    }

    func needsImageEncoderCompile() async -> Bool { await base.needsImageEncoderCompile() }

    func compileImageEncoder() async throws(PhotoIndexError) {
        do throws(ModelError) { try await base.compileImageEncoder() } catch { throw .lifted(error, installs: installs) }
    }

    struct Encoder: ImageEncoding {
        let base: any ImageEncoding<ModelError>
        let installs: Bool

        var batchSize: Int { base.batchSize }

        func embed(_ images: [CGImage]) async throws(PhotoIndexError) -> [[Float]?] {
            do throws(ModelError) { return try await base.embed(images) } catch { throw .lifted(error, installs: installs) }
        }

        func settle() async { await base.settle() }
        func unload() async { await base.unload() }
    }
}

/// The encoders a pass loads, while they load. A cold load does not look at cancellation, so a pass stopped during it
/// leaves it running: the next pass that asks for as many encoders while nobody waits for it takes it over, instead of
/// loading the model a second time beside it. Nothing is kept once it ends, and encoders nobody took are unloaded.
final class EncoderLoad: Sendable {
    typealias Loaded = Result<[any ImageEncoding<PhotoIndexError>], PhotoIndexError>

    private struct Running {
        let id: UUID
        let count: Int
        let task: Task<Loaded, Never>
        var waiting: Int
    }

    private let running = Mutex<Running?>(nil)

    func encoders(count: Int, _ load: @escaping @Sendable () async -> Loaded) async throws(PhotoIndexError) -> [any ImageEncoding<PhotoIndexError>] {
        let joined: (id: UUID, task: Task<Loaded, Never>)? = running.withLock { running in
            if var left = running {
                // Another caller's encoders are never shared: two passes would use and unload the same ones.
                guard left.count == count, left.waiting == 0 else { return nil }
                left.waiting = 1
                running = left
                return (left.id, left.task)
            }
            let id = UUID()
            let task = Task { [self] in
                let loaded = await load()
                let orphaned = self.running.withLock { running in
                    guard running?.id == id else { return false }
                    defer { running = nil }
                    return running?.waiting == 0
                }
                // Stopped during the load with no pass to take it over: nobody else will unload them.
                if orphaned, case .success(let encoders) = loaded {
                    for encoder in encoders { await encoder.unload() }
                }
                return loaded
            }
            running = Running(id: id, count: count, task: task, waiting: 1)
            return (id, task)
        }
        guard let joined else { return try await load().get() }
        // Left as the caller is cancelled, not once its task runs again: the next pass may ask before that.
        let left = Mutex(false)
        // Set when this caller leaves after the load ended counting on it: its encoders are then this caller's to unload.
        let handedOver = Mutex(false)
        let leave = { @Sendable [self] in
            guard !left.withLock({ defer { $0 = true }; return $0 }) else { return }
            let counted = running.withLock { running in
                guard running?.id == joined.id else { return false }
                running?.waiting -= 1
                return true
            }
            handedOver.withLock { $0 = !counted }
        }
        let loaded = await withTaskCancellationHandler {
            await Indexer<PhotoIndexError>.unlessCancelled { await joined.task.value }
        } onCancel: {
            leave()
        }
        leave()
        guard let loaded else {
            if handedOver.withLock({ $0 }) {
                Task { if case .success(let encoders) = await joined.task.value { for encoder in encoders { await encoder.unload() } } }
            }
            throw .model(.cancelled)
        }
        return try loaded.get()
    }
}

struct PlacesAdapter: PlaceLookupLoading {
    let base: any PlaceLookupLoading<PlacesError>

    var isInstalled: Bool { base.isInstalled }

    func lookup() throws(PhotoIndexError) -> any PlaceLookup {
        do throws(PlacesError) { return try base.lookup() } catch { throw .places(error) }
    }
}

/// The index as search reads it, with its errors as the facade's.
struct StoreAdapter: SearchIndex, RowScanning {
    let store: any SearchIndex<IndexError>

    func settled(_ query: PhotoQuery) throws(PhotoIndexError) -> PhotoQuery { try lift { () throws(IndexError) in try store.settled(query) } }
    func progress() throws(PhotoIndexError) -> IndexProgress { try lift { () throws(IndexError) in try store.progress() } }
    func vector(for id: String) throws(PhotoIndexError) -> [Float]? { try lift { () throws(IndexError) in try store.vector(for: id) } }
    func records(ids: [String]) throws(PhotoIndexError) -> [PhotoRecord] { try lift { () throws(IndexError) in try store.records(ids: ids) } }

    func wordRanks(for texts: [String], limit: Int) throws(PhotoIndexError) -> [String: Int] {
        try lift { () throws(IndexError) in try store.wordRanks(for: texts, limit: limit) }
    }

    func withWords(among ids: [String]) throws(PhotoIndexError) -> Set<String> { try lift { () throws(IndexError) in try store.withWords(among: ids) } }
    func holdsReadText() throws(PhotoIndexError) -> Bool { try lift { () throws(IndexError) in try store.holdsReadText() } }
    func categories(of ids: [String]) throws(PhotoIndexError) -> [String: String] { try lift { () throws(IndexError) in try store.categories(of: ids) } }

    func wordsFound(of texts: [String], in ids: [String]) throws(PhotoIndexError) -> [String: [String]] {
        try lift { () throws(IndexError) in try store.wordsFound(of: texts, in: ids) }
    }
    func text(of id: String) throws(PhotoIndexError) -> String? { try lift { () throws(IndexError) in try store.text(of: id) } }

    func filterCoverage(for query: PhotoQuery) throws(PhotoIndexError) -> [FilterCoverage] {
        try lift { () throws(IndexError) in try store.filterCoverage(for: query) }
    }

    func locations(_ query: PhotoQuery) throws(PhotoIndexError) -> [PhotoLocation] {
        try lift { () throws(IndexError) in try store.locations(query) }
    }

    func scanningRows<Result>(_ query: PhotoQuery, _ body: (RowScan) throws -> Result) throws(PhotoIndexError) -> Result? {
        guard let rows = store as? any RowScanning<IndexError> else { return nil }
        return try lift { () throws(IndexError) in try rows.scanningRows(query, body) }
    }

    func scanFrames(_ visit: (String, Double, UnsafeBufferPointer<Float16>) throws -> Void) throws(PhotoIndexError) {
        var thrown: (any Error)?
        do throws(IndexError) {
            try store.scanFrames { id, time, vector in
                do { try visit(id, time, vector) } catch { thrown = error; throw error }
            }
        } catch { throw Self.reported(error, visitor: thrown) }
    }

    func scanVectors(_ query: PhotoQuery, _ visit: (_ id: String, _ location: Coordinate?, _ vector: UnsafeBufferPointer<Float16>) throws -> Void) throws(PhotoIndexError) {
        var thrown: (any Error)?
        do throws(IndexError) {
            try store.scanVectors(query) { id, location, vector in
                do { try visit(id, location, vector) } catch { thrown = error; throw error }
            }
        } catch { throw Self.reported(error, visitor: thrown) }
    }

    func scan(_ query: PhotoQuery, withVectors: Bool, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>?) throws -> Void) throws(PhotoIndexError) {
        var thrown: (any Error)?
        do throws(IndexError) {
            try store.scan(query, withVectors: withVectors) { record, vector in
                do { try visit(record, vector) } catch { thrown = error; throw error }
            }
        } catch { throw Self.reported(error, visitor: thrown) }
    }

    func scanOldestFirst(_ query: PhotoQuery, _ visit: (PhotoRecord, UnsafeBufferPointer<Float16>) throws -> Void) throws(PhotoIndexError) {
        var thrown: (any Error)?
        do throws(IndexError) {
            try store.scanOldestFirst(query) { record, vector in
                do { try visit(record, vector) } catch { thrown = error; throw error }
            }
        } catch { throw Self.reported(error, visitor: thrown) }
    }

    private func lift<T>(_ call: () throws(IndexError) -> T) throws(PhotoIndexError) -> T {
        do throws(IndexError) { return try call() } catch { throw .index(error) }
    }

    /// A scan whose visitor threw reports the visitor's own error, not the store's.
    private static func reported(_ error: IndexError, visitor: (any Error)?) -> PhotoIndexError {
        (visitor as? PhotoIndexError) ?? .index(error)
    }
}

extension IndexSummary {
    /// Two passes of one call as one: what both did, and where the second left the index.
    func followed(by next: IndexSummary) -> IndexSummary {
        var sync = self.sync
        for (source, later) in next.sync {
            let earlier = sync[source]
            sync[source] = SyncSummary(
                inserted: (earlier?.inserted ?? 0) + later.inserted, updated: (earlier?.updated ?? 0) + later.updated,
                deleted: (earlier?.deleted ?? 0) + later.deleted, total: later.total)
        }
        return IndexSummary(
            sync: sync, embedded: embedded + next.embedded, failed: failed + next.failed, unavailable: next.unavailable,
            fromLocal: fromLocal + next.fromLocal, fromRemote: fromRemote + next.fromRemote, encoders: max(encoders, next.encoders),
            duration: duration + next.duration, embeddingDuration: embeddingDuration + next.embeddingDuration, progress: next.progress,
            notAnswering: next.notAnswering, paused: next.paused, timedOut: next.timedOut)
    }
}

/// A pass's photos as steps of a progress bar: each photo once as the library lists it, once as the listing is
/// saved and once as it is embedded, so a bar moves from the listing's first count. Until the embedding starts
/// the bar counts as many photos to embed as the library holds. A listing after the embedding started is a
/// second look at a library that changed, and moves nothing; the bar never moves back.
struct IndexSteps {
    /// Each listing step's percent of the photos' listing share. Measured for 50,350 photos on an iPad Pro (M1)
    /// in front: the photos 14.6 s and the albums 4.7 s; the people and the faces Photos names are not timed yet.
    private static let listingPercent: KeyValuePairs<LibraryStep, Int> = [.photos: 68, .people: 5, .albums: 22, .namedFaces: 5]
    /// Each saving step's percent of the photos' saving share. Measured for 50,350 photos on an iPad Pro (M1): the
    /// photos 24.0 s, the albums 5.7 s and the events 10.7 s; naming places is not timed yet.
    private static let savingPercent: KeyValuePairs<LibraryStep, Int> = [.photos: 56, .albums: 14, .events: 23, .places: 7]
    /// Steps for waiting on the model, one for each second the pass says it still waits: a cold load took 25 to 30 s on that iPad.
    static let modelSteps = 30

    private var library = 0
    private var waited = 0
    private var embedding = false
    private var completed = 0
    /// The steps counted before the embedding, fixed when it starts.
    private var ahead = 0

    /// The steps done and in all after `status`; nil when it gives nothing to count.
    mutating func after(_ status: IndexStatus) -> (completed: Int, total: Int)? {
        switch status {
        case .readingLibrary(let listing?) where !embedding && listing.total > 0:
            library = listing.total
            return counted(share(of: Self.listingPercent, .photos, done: listing.total - listing.remaining, of: listing.total), of: before)
        case .listingLibrary(let step) where !embedding && library > 0:
            return counted(share(of: Self.listingPercent, step, done: 0, of: 1), of: before)
        case .savingLibrary(let step, let done, let total) where !embedding && library > 0 && total > 0:
            return counted(library + share(of: Self.savingPercent, step, done: done, of: total), of: before)
        case .loadingModel where !embedding:
            waited = min(waited + 1, Self.modelSteps - 1)
            return counted(2 * library + waited, of: before)
        case .embedding(let photos, _) where photos.total > 0:
            if !embedding {
                embedding = true
                // A first index embeds while the library is still listed: only the steps it had counted come before.
                let listed = completed >= 2 * library
                ahead = !listed ? completed : library > 0 || waited > 0 ? 2 * library + Self.modelSteps : 0
            }
            return counted(ahead + photos.total - photos.remaining, of: ahead + photos.total)
        default:
            return nil
        }
    }

    /// The steps in all before the embedding starts: the library listed and saved, and the model's wait.
    private var before: Int { 3 * library + Self.modelSteps }

    /// The library's steps once `step` of `shares` is `done` of `total` rows through.
    private func share(of shares: KeyValuePairs<LibraryStep, Int>, _ step: LibraryStep, done: Int, of total: Int) -> Int {
        let ahead = shares.prefix { $0.key != step }.reduce(0) { $0 + $1.value }
        let percent = shares.first { $0.key == step }?.value ?? 0
        return library * (ahead * total + percent * min(done, total)) / (100 * total)
    }

    private mutating func counted(_ done: Int, of total: Int) -> (completed: Int, total: Int) {
        completed = min(max(completed, done), total)
        return (completed, total)
    }
}

#if compiler(>=6.4) && canImport(Foundation, _version: 5027)
@available(macOS 27, iOS 27, visionOS 27, *)
extension ProgressManager {
    /// Completed: a total never set, or 0, becomes 1.
    func finish() {
        setCounts { completed, total in
            let all = max(total ?? 1, 1)
            total = all
            completed = all
        }
    }
}
#endif
