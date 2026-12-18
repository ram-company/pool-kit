import CoreGraphics
public import Foundation
@_spi(PoolCLI) public import PoolCategories
@_spi(PoolCLI) import PoolCategoriesHead
public import PoolDownloads
import PoolDownloadsURLSession
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) public import PoolLicensing
@_spi(PoolCLI) import PoolLicensingURLSession
@_spi(PoolCLI) public import PoolModels
@_spi(PoolCLI) import PoolModelsSigLIP
@_spi(PoolCLI) public import PoolPeople
@_spi(PoolCLI) import PoolPeopleFile
import PoolPhotoLibrary
@_spi(PoolCLI) public import PoolPlaces
@_spi(PoolCLI) public import PoolProfileHead
@_spi(PoolCLI) public import PoolScheduling
#if os(iOS) || os(visionOS)
@_spi(PoolCLI) import PoolSchedulingBackgroundTasks
#endif
@_spi(PoolCLI) import PoolPlacesGeoNames
@_spi(PoolCLI) public import PoolSearch
public import PoolSources
@_spi(PoolCLI) import PoolTextVision
import PoolThumbnailsFile
import Synchronization

/// What a host builds Pool from. Start from `standard(directory:)` and replace any piece.
public struct PoolConfig: Sendable {
    /// The folder Pool keeps its files in: the index, its lock, places and thumbnails.
    /// One index per folder: every write to it, from any `PhotoIndex` in any process, holds the lock here.
    public var directory: URL
    /// The folder the search model and the photo categories head are downloaded to and loaded from: `directory`
    /// unless `standard(directory:modelDirectory:)` was given another. Set with the pieces that read it, so it is fixed here.
    public let modelDirectory: URL
    /// Whether the config's model reads text. Without it, what embeds a text throws `.notSupported`: searching by text
    /// and leaving out by text, a text's embedding or fit, and watches. Set with the pieces that read it, as `modelDirectory` is.
    public let searchesText: Bool
    /// The Photos library, or nil for a host without one.
    public var photoLibrary: (any AssetSource)?
    /// What the person said about people.
    @_spi(PoolCLI) public var people: any PeopleStore
    /// The search model whose vectors the index holds and searches rank by.
    public var model: SearchModel
    /// The backend that embeds photos and text for `model`; one it cannot run is an error, so vectors
    /// are never stored under another model's signature.
    @_spi(PoolCLI) public var makeEmbedding: @Sendable (_ model: SearchModel) throws(ModelError) -> any EmbeddingBackend<ModelError>
    /// Opens the index in `directory` of the vectors made under `signature`; `people` answers what the
    /// index is asked about people. `.writing` makes and migrates it, and is asked only while the index's
    /// lock is held; `.reading` never writes, and fails while there is no index or it waits for a migration.
    @_spi(PoolCLI) public var openIndex: @Sendable (_ signature: String, _ people: any PeopleStore, _ access: IndexAccess) throws(IndexError)
        -> any IndexStore<IndexError> & SearchIndex<IndexError>
    /// How a pass schedules its work: workers, encoders, which job.
    public var indexOptions: IndexOptions
    /// Fetches model and place files, on the networks its policy allows.
    public var downloader: any Downloader
    /// The place names a pass gives photos, asked at every pass.
    @_spi(PoolCLI) public var places: any PlaceLookupLoading<PlacesError>
    /// Reads the text in photos, for `PhotoIndex.readText(in:)`.
    @_spi(PoolCLI) public var textReader: any TextReading
    /// Loads the screenshot labeler for `model` on each call; nil for a model it cannot read or before its files are installed.
    @_spi(PoolCLI) public var makeScreenshotLabeler: @Sendable (_ model: SearchModel) throws(ModelError) -> (any CategoryLabeling)?
    /// Loads the labeler of photos that are not screenshots on each call; nil when none is installed.
    @_spi(PoolCLI) public var makePhotoLabeler: @Sendable () -> (any CategoryLabeling)?
    /// Installs what `model` and the photo labeler need that is missing, through `downloader`, reporting
    /// bytes done and the total of what is missing; fetches nothing that is there, and reports nothing
    /// when nothing is missing, so `modelDownload` ends at `.nothingToFetch` (or stays `.done` after a
    /// download in this process). Nil for a config whose files the host puts in `directory` itself:
    /// `prepare()` then fetches nothing, and a load that finds no files throws `.installsNothing`.
    /// PoolKit runs it one call at a time in a process and takes no lock file around it, since a download
    /// may go on while the app is suspended: one that writes where another process reads makes each file
    /// whole before it appears.
    @_spi(PoolCLI) public var installMissing: (@Sendable (
        _ model: SearchModel, _ downloader: any Downloader, _ progress: @escaping @Sendable (_ done: Int64, _ total: Int64) -> Void
    ) async throws(PhotoIndexError) -> Void)?
    /// Wakes the app in the background to keep the index current once the host opts in
    /// (`PhotoIndex.setKeepsCurrent(_:)`); nil where there is none, as on a Mac.
    @_spi(PoolCLI) public var scheduler: (any BackgroundScheduler)?
    /// When indexing may use the device: every pass, background wakes included, asks it before it starts, once
    /// the library is listed and before each photo it loads, and `status` says `.paused` with the reason while it holds indexing back.
    public var power = PowerPolicy.pauseOnLowPower
    /// Keeps a first index the person starts running after they leave the app (`indexContinuingInBackground(title:subtitle:)`);
    /// nil where the system has none: before iOS 26, on visionOS and on a Mac.
    @_spi(PoolCLI) public var continuedProcessing: (any ContinuedProcessing)?
    /// Gives the scorers `PhotoIndex.profile(_:)` reads the index's vectors with, on each call: the ones the
    /// package ships unless a host replaces them; nil when the config has none.
    @_spi(PoolCLI) public var makeProfileHead: @Sendable () -> ProfileHead? = { ProfileHead.bundled }
    /// Work a call started and did not finish (`PhotoIndex.unfinished`) goes on by itself the first time the app
    /// is active after a launch, and at each later activation while work is left, as a pass while it is open;
    /// without a scheduler, as on a Mac, as soon as the `PhotoIndex` is made. With `keepsCurrent` on, text waits
    /// for the activation pass. A call that ends with work left while the app is open, a cancelled one included, is
    /// tried again after a wait of about a second that grows to a minute while tries save nothing; one paused for heat
    /// or Low Power Mode goes on once that lifts; while the app is away, the next activation tries at once. On by default.
    public var resumesUnfinishedWork = true
    /// What the device reports; tests replace it.
    var device: @Sendable () -> DeviceConditions = { DeviceConditions.current() }
    /// Yields when Low Power Mode or the device's heat may have changed; tests post by hand.
    var deviceChanges: @Sendable () -> AsyncStream<Void> = { DeviceConditions.changes() }
    /// How long a pass trusts what the device reported; tests ask every time.
    var deviceSampling: Duration = .milliseconds(500)
    /// Waits out the delay before unfinished work is tried again while the app is open; tests end it by hand.
    var resumeWait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// How good a picture is for `bestShot(in:)`, higher is better; nil when it cannot be rated. Tests rate by hand.
    var ratePicture: @Sendable (CGImage) async -> Double? = { await PictureRating.rate($0) }
    /// The app's publishable key from platform.pool.day, which production use needs. Nil or blank: no License Check.
    /// Leave it out while building and testing: PoolKit never checks in Debug builds, the Simulator or unit tests.
    public var publishableKey: String?
    /// The app the License Check names, only for a process without a bundle identifier; an app sends its own.
    /// Letters, digits, dots and dashes, starting with a letter or digit, at most 155: PoolKit never sends one the
    /// server would refuse, and `licenseStatus` is then `.off(.invalidAppID)`.
    public var appID: String?
    /// Sends the License Check's one request; replace it to route it through your own networking.
    @_spi(PoolCLI) public var licenseTransport: any LicenseTransport = URLSessionLicenseTransport()
    /// Where `PhotoIndex` keeps the thumbnails it loads: by default PoolKit's store in the `Thumbnails` folder of
    /// `directory`, the most recently used in memory and those up to 88 pixels in one file. Give your own
    /// to keep them elsewhere, or PoolKit's with other limits.
    public var thumbnails: any ThumbnailStore
    /// On the M6 and A20 Pro, which have two Neural Engines, models compile only the program split across
    /// both, on one thread, through a private Core ML option, which may make a model's first load faster (not
    /// measured); elsewhere nothing changes. On unless the app turns it off. A private option can draw questions
    /// in App Store review: `false` turns it off. Making a `PhotoIndex` with `false` turns it off for the rest of
    /// the process, whatever later configs say.
    public var fasterNeuralEngineCompile = true
    /// The face model faces are read with and how they are grouped into people; nil, the default, reads
    /// no faces. PoolKit ships no face model: see `FaceSetup`.
    public var faces: FaceSetup?

    @_spi(PoolCLI) public init(
        directory: URL, photoLibrary: (any AssetSource)?, people: any PeopleStore,
        model: SearchModel, makeEmbedding: @escaping @Sendable (_ model: SearchModel) throws(ModelError) -> any EmbeddingBackend<ModelError>,
        openIndex: @escaping @Sendable (_ signature: String, _ people: any PeopleStore, _ access: IndexAccess) throws(IndexError)
            -> any IndexStore<IndexError> & SearchIndex<IndexError>,
        indexOptions: IndexOptions, downloader: any Downloader, places: any PlaceLookupLoading<PlacesError>, textReader: any TextReading,
        makeScreenshotLabeler: @escaping @Sendable (_ model: SearchModel) throws(ModelError) -> (any CategoryLabeling)?,
        makePhotoLabeler: @escaping @Sendable () -> (any CategoryLabeling)?,
        installMissing: (@Sendable (
            _ model: SearchModel, _ downloader: any Downloader, _ progress: @escaping @Sendable (_ done: Int64, _ total: Int64) -> Void
        ) async throws(PhotoIndexError) -> Void)? = nil,
        scheduler: (any BackgroundScheduler)? = nil,
        thumbnails: (any ThumbnailStore)? = nil,
        modelDirectory: URL? = nil,
        searchesText: Bool = true
    ) {
        self.directory = directory
        self.modelDirectory = modelDirectory ?? directory
        self.searchesText = searchesText
        self.photoLibrary = photoLibrary
        self.people = people
        self.model = model
        self.makeEmbedding = makeEmbedding
        self.openIndex = openIndex
        self.indexOptions = indexOptions
        self.downloader = downloader
        self.places = places
        self.textReader = textReader
        self.makeScreenshotLabeler = makeScreenshotLabeler
        self.makePhotoLabeler = makePhotoLabeler
        self.installMissing = installMissing
        self.scheduler = scheduler
        self.thumbnails = thumbnails ?? FileThumbnailStore.shared(directory: directory.appending(path: Self.thumbnailsFolder))
    }

    /// The folder in `directory` PoolKit's thumbnail store keeps its files in.
    static let thumbnailsFolder = "Thumbnails"

    /// Photos through PhotoKit alone, the people record as a JSON file in `directory`, no face model
    /// (set `faces` to read faces), SigLIP 2 from its files in `directory`,
    /// the index as one SQLite file there, downloads on URLSession, the GeoNames places installed there,
    /// Vision's text reader, and both category labelers once their files are there, which `installMissing`
    /// fetches into `directory`: SigLIP 2's files and the photo categories head, with progress over the
    /// bytes of what is missing that ends at the total (no call when nothing is missing). On iOS and visionOS the scheduler is
    /// BackgroundTasks' (it wakes the app only once the host opts in), and a pass runs
    /// one encoder, on the Neural Engine (while the app is in the foreground a copy on the GPU embeds until the model's
    /// first compile there ends, and never in the background), and a download on an expensive network fails. Downloads there
    /// run on the app's background session, `<bundle id>.pool.downloads`, so they go on when the person
    /// leaves the app: see `PhotoIndex.handleBackgroundDownloadEvents(for:)`.
    /// Nothing is read until a piece is used.
    ///
    /// The model files go to `modelDirectory` when given, else to `directory`. Two of your own apps can
    /// download them once by giving the same folder, one both can reach; choosing and sharing it is the app's
    /// part. Each keeps its own index in its `directory`. Every file is placed whole once its SHA-256 matches,
    /// a file already there is not fetched again, and a model loads only from a complete install of this build's files.
    ///
    /// `searchesText: false` is for an app that only compares pictures: `prepare()` then fetches SigLIP 2's image model
    /// alone, 93 MB instead of 376 MB. Similar photos, similar groups, pictures' embeddings, `profile(_:)` and the
    /// filters (dates, places, kinds, people, words read in photos) work as with it on. What embeds a text throws
    /// `.notSupported` (see `searchesText`), and no photo gets a category or an auto album, since the labelers need the
    /// text model too. The vectors are the same, so an app that turns text on later keeps its index: the next `prepare()`
    /// fetches only the files that are missing, and the next pass gives the photos their categories.
    public static func standard(directory: URL, modelDirectory: URL? = nil, searchesText: Bool = true) -> PoolConfig {
        let models = modelDirectory ?? directory
        let places = directory.appending(path: Places.folderName)
        let platform = Platform.current
        var config = PoolConfig(
            directory: directory, photoLibrary: PhotoLibrarySource(),
            people: JSONPeopleStore(url: JSONPeopleStore.fileURL(in: directory)),
            model: .siglip2,
            makeEmbedding: { model throws(ModelError) -> any EmbeddingBackend<ModelError> in
                guard model.isBuiltIn else { throw .invalidArgument("The standard setup runs SigLIP 2 only, not \(model.id).") }
                return SigLIPBackend(in: models, gpu: platform.gpu)
            },
            openIndex: { (signature, people, access) throws(IndexError) -> any IndexStore<IndexError> & SearchIndex<IndexError> in
                try PhotoStore(
                    url: directory.appending(path: PhotoStore.fileName), signature: signature, people: people,
                    countries: Places.Countries(directory: places), categoryNames: PhotoCategoryHead.installed(in: models)?.albumCategories ?? [],
                    creatorSource: PhotoLibrarySource.sourceID, readOnly: access == .reading,
                )
            },
            indexOptions: platform.indexOptions,
            downloader: platform.downloader,
            places: InstalledPlaces(directory: places),
            textReader: TextReader(),
            makeScreenshotLabeler: { model throws(ModelError) -> (any CategoryLabeling)? in
                // Its vote embeds texts, so without them nothing is labelled, whatever another install left in the folder.
                searchesText ? try ScreenshotLabeler(model: model, in: models)?.ready() : nil
            },
            makePhotoLabeler: { PhotoCategoryHead.installed(in: models) },
            installMissing: { model, downloader, progress throws(PhotoIndexError) in
                guard model.isBuiltIn else { throw .model(.invalidArgument("The standard setup installs SigLIP 2 only, not \(model.id).")) }
                // Photos are labelled only together with screenshots, so without text the categories head has no use either.
                if searchesText {
                    try await installStandard(in: models, downloader: downloader, progress: progress)
                } else {
                    try await installStandard(in: models, downloader: downloader, models: Models.imageModel(), head: nil, progress: progress)
                }
            },
            scheduler: platform.scheduler,
            modelDirectory: models,
            searchesText: searchesText)
        config.continuedProcessing = platform.continuedProcessing
        return config
    }

    /// SigLIP 2's files (`models`) and the photo categories head, with progress over the bytes of what is missing:
    /// all of `models` while their install is not complete (those already there count as done as
    /// they are checked, so they are hashed once) and the head, unless it is nil, when it is missing. It starts at 0,
    /// ends at that total, and reports nothing when nothing is missing.
    static func installStandard(
        in directory: URL, downloader: some Downloader, models: [Models.Pin] = Models.published,
        head: PhotoCategoryHead.Pin? = PhotoCategoryHead.published, progress: @escaping @Sendable (_ done: Int64, _ total: Int64) -> Void,
    ) async throws(PhotoIndexError) {
        let modelsMissing = !Models.isInstalled(in: directory, pins: models)
        let missingHead = head.flatMap { PhotoCategoryHead.isInstalled(in: directory, pin: $0) ? nil : $0 }
        let modelBytes = modelsMissing ? models.reduce(0) { $0 + $1.byteCount } : 0
        let total = modelBytes + Int64(missingHead?.byteCount ?? 0)
        guard total > 0 else { return }
        progress(0, total)
        // Reported under the lock, so the two installs' counts reach `progress` in order.
        let counted = Mutex((models: Int64(0), head: Int64(0)))
        let count: @Sendable (_ update: (inout (models: Int64, head: Int64)) -> Void) -> Void = { update in
            counted.withLock { counts in
                update(&counts)
                progress(counts.models + counts.head, total)
            }
        }
        // Asked for together, so a background session that finishes without the app has every file in hand.
        // A model file's failure wins and cancels the head, which may be waiting for a network. The head's waits
        // for the model files, so which fails first offline never changes the code an app branches on.
        let (fetchedModels, fetchedHead) = await withTaskGroup(of: InstallPart.self) { group in
            if modelsMissing {
                group.addTask { .models(await fetchModels(in: directory, pins: models, downloader: downloader) { done in count { $0.models = done } }) }
            }
            if let missingHead { group.addTask { .head(await fetchHead(missingHead, downloader: downloader)) } }
            var fetched: (models: Result<Void, ModelError>?, head: Result<URL, CategoryError>?) = (nil, nil)
            for await part in group {
                switch part {
                case .models(let result):
                    fetched.models = result
                    if case .failure = result { group.cancelAll() }
                case .head(let result):
                    fetched.head = result
                }
            }
            return fetched
        }
        let headFile = try? fetchedHead?.get()
        let discardHead = { if let headFile { try? FileManager.default.removeItem(at: headFile) } }
        if case .failure(let error)? = fetchedModels {
            discardHead()
            throw .model(error)
        }
        // Only finishing the install keeps other processes out: a download may outlast the app's time in the foreground.
        do throws(PhotoIndexError) {
            try await ModelInstallation.placing(in: directory) { () throws(PhotoIndexError) in
                if fetchedModels != nil {
                    do throws(ModelError) { try Models.markComplete(in: directory, pins: models) } catch { throw .model(error) }
                }
                if let headFile {
                    do throws(CategoryError) { try PhotoCategoryHead.place(headFile, in: directory) } catch { throw .category(error) }
                }
            }
        } catch {
            discardHead()
            throw error
        }
        if case .failure(let error)? = fetchedHead { throw .category(error) }
        count { $0 = (models: modelBytes, head: total - modelBytes) }
    }

    private enum InstallPart: Sendable {
        case models(Result<Void, ModelError>)
        case head(Result<URL, CategoryError>)
    }

    private static func fetchModels(
        in directory: URL, pins: [Models.Pin], downloader: some Downloader, progress: @escaping @Sendable (Int64) -> Void,
    ) async -> Result<Void, ModelError> {
        do throws(ModelError) {
            return .success(try await Models.fetch(in: directory, pins: pins, downloader: downloader) { done, _ in progress(done) })
        } catch {
            return .failure(error)
        }
    }

    private static func fetchHead(_ pin: PhotoCategoryHead.Pin, downloader: some Downloader) async -> Result<URL, CategoryError> {
        do throws(CategoryError) {
            return .success(try await PhotoCategoryHead.fetch(pin, downloader: downloader))
        } catch {
            return .failure(error)
        }
    }
}

/// How `PoolConfig.openIndex` opens the index.
@_spi(PoolCLI) public enum IndexAccess: Sendable, Hashable {
    /// For search: nothing is made, migrated or written.
    case reading
    /// For a pass or a removal, under the index's lock: made and migrated when needed.
    case writing
}

/// The settings that differ by platform. A Mac's were measured on a Mac; an iPhone indexes with what
/// iOS allows an app in the background.
struct Platform: Sendable {
    var indexOptions: IndexOptions
    var gpu: SigLIPBackend.GPUUse
    var downloadPolicy: DownloadPolicy

    var continuedProcessing: (any ContinuedProcessing)? {
        #if os(iOS)
        if #available(iOS 26, *), BackgroundTaskEntries.runsBackgroundTasks(in: .main) { return SystemContinuedProcessing() }
        #endif
        return nil
    }

    /// On iOS and visionOS the app's background session, so a download goes on when the person leaves.
    var downloader: URLSessionDownloader {
        #if os(iOS) || os(visionOS)
        if let identifier = PhotoIndex.backgroundDownloadsIdentifier { return .background(identifier: identifier, policy: downloadPolicy) }
        #endif
        return URLSessionDownloader(policy: downloadPolicy)
    }

    var scheduler: (any BackgroundScheduler)? {
        #if os(iOS) || os(visionOS)
        BackgroundTaskEntries.runsBackgroundTasks(in: .main) ? SystemBackgroundScheduler() : nil
        #else
        nil
        #endif
    }

    static var current: Platform {
        #if os(macOS)
        mac
        #else
        phone
        #endif
    }

    static let mac = Platform(indexOptions: IndexOptions(), gpu: .always, downloadPolicy: .standard)

    /// One encoder on the Neural Engine, and as many photos loading at once as the Pool app's engine
    /// prepares (`IndexingQueue.maxConcurrentAssetPreparations`). The first Neural Engine load after an install
    /// compiles for 21-32 s on an iPhone 17 Pro Max, so in the foreground a GPU copy embeds until it ends.
    static let phone: Platform = {
        var options = IndexOptions()
        options.encoders = 1
        options.localWorkers = 10
        options.remoteWorkers = 10
        return Platform(indexOptions: options, gpu: .standInInForeground, downloadPolicy: DownloadPolicy(allowsExpensiveNetworks: false))
    }()
}

/// The GeoNames place names installed in `directory`.
struct InstalledPlaces: PlaceLookupLoading {
    let directory: URL

    var isInstalled: Bool { Places.isInstalled(in: directory) }

    func lookup() throws(PlacesError) -> any PlaceLookup {
        try Places.load(from: directory)
    }
}
