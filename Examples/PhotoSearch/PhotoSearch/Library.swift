import Observation
import Photos
import PoolKit
import PoolPhotoLibrary
import PoolThumbnailsFile

/// The library and its index; keeps only what PoolKit cannot know: access and the last failure.
@MainActor @Observable
final class Library {
    enum Access: Equatable {
        case notAsked
        case denied
        /// The person shared only some photos.
        case limited
        case full

        init(_ status: PHAuthorizationStatus) {
            self = switch status {
            case .notDetermined: .notAsked
            case .limited: .limited
            case .authorized: .full
            default: .denied
            }
        }

        var isGranted: Bool { self == .limited || self == .full }
    }

    /// A call that failed, in words for the person, and what "Try Again" starts.
    struct Failure: Equatable {
        enum Retry: Equatable {
            case prepare
            case index
        }

        var message: String
        var retry: Retry

        /// Whether it is still what to show while a pass works. A pass that failed is not: PoolKit goes on with saved
        /// work by itself, and that pass has its own end.
        var standsDuringAPass: Bool { retry == .prepare }
    }

    private(set) var access: Access
    private(set) var failure: Failure?
    /// Every photo, newest first, read by Photos as the grid asks; nil until access is granted.
    private(set) var allPhotos: PHFetchResult<PHAsset>?
    /// How Photos turned the fetch before `allPhotos` into it, so the grid animates the change in place.
    private(set) var photosChange: PHFetchResultChangeDetails<PHAsset>?
    private var progressRead = LatestRead<IndexProgress>()
    /// The last search's results; nil before one has returned, and after the search is cleared.
    private(set) var results: SearchResults?
    /// Whether work a kill or a stop cut short is saved on disk; read again whenever a pass settles.
    private(set) var owesIndex = false
    /// Whether a pass ran in this launch, so saved work is no longer about to be resumed.
    private(set) var ranThisLaunch = false
    /// The person stopped the last pass the sample started, from the system's progress.
    private(set) var stopped = false
    /// The system took back the last pass while the person was away; it goes on when they return.
    private(set) var leftDuringPass = false
    /// The model is in place, so a pass can start.
    private(set) var prepared = false
    private(set) var isActive = false
    /// Counts the times the person left the app, so a pass knows whether they left while it ran.
    private var departures = 0
    private var passInFlight = false
    /// A pass has ended well before; an empty library's index holds nothing even then.
    private(set) var indexedOnce: Bool
    /// Everyone in the photos, once faces are read; empty without a face model.
    private(set) var people: [PersonSummary] = []
    /// New photos of receipts the watch found and nobody has looked at yet, newest first.
    private(set) var newReceipts: [WatchMatch] = []

    let photos: PhotoIndex
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        let directory = URL.applicationSupportDirectory.appending(path: "PoolKit")
        var config = PoolConfig.standard(directory: directory)
        // A caching manager lets the grid's prefetch get PhotoKit ready too, not only PoolKit's thumbnail store.
        config.photoLibrary = PhotoLibrarySource(images: .photoKit(PHCachingImageManager()))
        // Room for about 450 of this grid's tiles (270 KB each), so a dozen screens stay in memory on the way back.
        config.thumbnails = FileThumbnailStore.shared(
            directory: URL.cachesDirectory.appending(path: "PoolKit/Thumbnails"),
            limits: FileThumbnailStore.Limits(memoryBytes: 128 * 1024 * 1024))
        config.faces = FaceModel.setup(in: directory)
        photos = PhotoIndex(config: config)
        // At every launch, before the first pass, so each pass checks the photos it adds. Only a search model
        // with no measured bar refuses the standard sensitivity, and then there is nothing to watch with.
        try? photos.watch(Self.receiptsWatch, for: "a receipt")
        self.defaults = defaults
        indexedOnce = defaults.bool(forKey: Self.indexedKey)
        access = Access(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    /// What the index on disk holds; nil before the first read.
    var indexed: IndexProgress? { progressRead.value }

    /// What the bar at the top shows.
    var bar: Bar {
        Bar(
            access: access, failure: failure, download: photos.modelDownload, status: photos.status,
            owesIndex: owesIndex, ranThisLaunch: ranThisLaunch, stopped: stopped, leftDuringPass: leftDuringPass)
    }

    /// The pass the sample starts by itself now, if one is due.
    var autoStart: AutoStart? {
        AutoStart(
            access: access, failure: failure, prepared: prepared, isActive: isActive,
            running: passInFlight || stage.running, indexedBefore: (indexed?.total ?? 0) > 0 || indexedOnce,
            owesIndex: owesIndex, ranThisLaunch: ranThisLaunch, leftDuringPass: leftDuringPass)
    }

    /// What fills the screen for `searching`.
    func content(searching: Bool) -> Content {
        Content(
            access: access, photoCount: allPhotos?.count, searching: searching, results: results, bar: bar, indexed: indexed)
    }

    /// Changes every 250 photos embedded and when a pass settles, so a search follows the index, not a call.
    var stage: Stage { Stage(photos.status) }

    /// Once access is granted, shows the photos, fetches the model, then starts the pass that is due.
    func accessChanged() async {
        guard access.isGranted else { return }
        allPhotos = Self.fetchAllPhotos()
        await prepare()
    }

    func allowAccessButtonTapped() async {
        access = Access(await PHPhotoLibrary.requestAuthorization(for: .readWrite))
    }

    func appBecameActive() async {
        isActive = true
        await startDuePasses()
    }

    func appLeft() {
        isActive = false
        departures += 1
    }

    /// Sets what PoolKit's decoded pictures may keep in memory; see `memoryPolicies(isActive:warned:)`.
    func pictureMemoryChanged(isActive: Bool, warned: Bool = false) {
        for policy in Self.memoryPolicies(isActive: isActive, warned: warned) { photos.memoryPolicy = policy }
    }

    /// The whole budget in front, a quarter away. A memory warning lets every picture go; in front the budget comes
    /// back at once, or the grid would read each tile again until the app leaves and returns.
    nonisolated static func memoryPolicies(isActive: Bool, warned: Bool) -> [ImageMemoryPolicy] {
        guard warned else { return [isActive ? .normal : .conserving] }
        return isActive ? [.minimal, .normal] : [.minimal]
    }

    /// Follows the library as photos arrive, change or leave the person's selection, while the screen is up.
    func watchLibrary() async {
        guard access.isGranted else { return }
        for await change in LibraryChanges.stream() {
            guard let photos = allPhotos, let details = change.changeDetails(for: photos) else { continue }
            photosChange = details
            allPhotos = details.fetchResultAfterChanges
        }
    }

    private static func fetchAllPhotos() -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return PHAsset.fetchAssets(with: options)
    }

    func resumeButtonTapped() async {
        await indexContinuing()
    }

    func tryAgainButtonTapped() async {
        switch failure?.retry {
        case .prepare: await prepare()
        case .index: await indexContinuing()
        case nil: break
        }
    }

    private func prepare() async {
        failure = nil
        do {
            try await photos.prepare()
        } catch {
            failure = Failure(message: error.personMessage, retry: .prepare)
            return
        }
        prepared = true
        await startDuePasses()
    }

    /// Runs each pass that comes due, so a pass the system took back while the person was away goes on once they return.
    private func startDuePasses() async {
        while let pass = autoStart {
            switch pass {
            case .continuing: await indexContinuing()
            case .newPhotos: await index { photos throws(PhotoIndexError) in try await photos.index() }
            }
        }
    }

    /// From iOS 26 the system keeps the pass running in the background. The first index needs no tap: it is the
    /// second step of the flow the person started by giving access, and the app asks from the foreground.
    private func indexContinuing() async {
        await index { photos throws(PhotoIndexError) in
            if #available(iOS 26, *) {
                try await photos.indexContinuingInBackground(title: "Indexing your photos")
            } else {
                try await photos.index()
            }
        }
    }

    private func index(_ pass: (PhotoIndex) async throws(PhotoIndexError) -> IndexSummary) async {
        guard !passInFlight else { return }
        passInFlight = true
        failure = nil
        stopped = false
        leftDuringPass = false
        ranThisLaunch = true
        let departuresBefore = departures
        defer {
            passInFlight = false
            readOwedWork()
        }
        do {
            let summary = try await pass(photos)
            await readNewReceipts()
            if summary.paused == nil {
                indexedOnce = true
                defaults.set(true, forKey: Self.indexedKey)
                await readPeople()
            }
        } catch where !error.isCancellation {
            failure = Failure(message: error.personMessage, retry: .index)
        } catch where departures > departuresBefore {
            leftDuringPass = true
        } catch {
            stopped = true
        }
    }

    private static let indexedKey = "indexedOnce"
    private static let receiptsWatch = "receipts"

    /// Reads what the index holds again: how far it is, and the work saved on disk.
    func stageChanged() async {
        guard access.isGranted else { return }
        if stage.running {
            // The running pass writes and clears the saved work itself; a read now would outlive it.
            ranThisLaunch = true
            owesIndex = false
            stopped = false
            if let failure, !failure.standsDuringAPass { self.failure = nil }
        } else {
            readOwedWork()
        }
        let read = progressRead.start()
        let found = try? await photos.progress()
        progressRead.finish(read, with: found, cancelled: Task.isCancelled)
    }

    private func readOwedWork() {
        owesIndex = photos.unfinished.contains { $0.kind == .index }
    }

    /// The watch's inbox keeps what earlier passes found until it is marked read, so a launch shows those too.
    private func readNewReceipts() async {
        newReceipts = (try? await photos.unreadMatches(for: Self.receiptsWatch)) ?? []
    }

    /// Marks the receipts shown as read; any a failed save leaves come back after the next pass.
    func markReceiptsRead() async {
        let shown = newReceipts
        newReceipts = []
        try? await photos.markRead(shown)
    }

    /// Reads the faces of what the pass added and lists the people, when the app gave a face model.
    private func readPeople() async {
        guard photos.config.faces != nil else { return }
        do {
            _ = try await photos.readFaces()
            // A search narrows to people by name, so groups nobody has named yet are left out.
            people = try await photos.people().filter { $0.name != nil }
        } catch {
            people = []
        }
    }

    /// Whether `text` or `person` asks for a search; the same rule decides what the screen shows and what is searched.
    nonisolated static func isSearching(_ text: String, person: PersonSummary?) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || person != nil
    }

    /// Searches what is indexed so far, narrowed to `person` when one is chosen; with neither, the results clear.
    func search(_ text: String, person: PersonSummary?) async {
        guard Self.isSearching(text, person: person) else {
            results = nil
            return
        }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var query = PhotoQuery()
        if !text.isEmpty { query.texts = [text] }
        if let person { query.people = [person.id] }
        query.limit = 60
        query.allowPartial = true
        // Before the model is in place a search has nothing to rank with: it shows as not indexed yet.
        let found = try? await photos.search(query)
        guard !Task.isCancelled else { return }
        results = found
    }
}

extension Library {
    /// What the bar at the top shows, worked out from PoolKit's state alone.
    enum Bar: Equatable {
        case hidden
        case downloading(Double)
        case waitingForNetwork(Double)
        /// Listing the library, then saving the listing: how far, when the source can count its photos.
        case readingLibrary(Double?)
        /// Saved work PoolKit resumes by itself before any pass in this launch, or a pass the system took back
        /// while the person was away, which goes on now they are back.
        case resuming
        case indexing(IndexProgress)
        /// Every photo is embedded; the pass reads creators, text and descriptions.
        case finishing
        case findingPeople
        /// The power setting stopped the pass; what it indexed is saved, and the person resumes it.
        case paused(IndexPause, IndexProgress)
        /// The person stopped the pass; resuming goes on from the saved batches.
        case stopped
        case failed(Failure)

        init(
            access: Access, failure: Failure?, download: ModelDownload, status: IndexStatus, owesIndex: Bool,
            ranThisLaunch: Bool, stopped: Bool, leftDuringPass: Bool
        ) {
            guard access.isGranted else {
                self = .hidden
                return
            }
            if let failure, failure.standsDuringAPass || !Stage(status).running {
                self = .failed(failure)
                return
            }
            switch status {
            case .readingLibrary(let listed):
                self = .readingLibrary(listed.map { Self.reading(listed: $0.total - $0.remaining, of: $0.total) })
                return
            case .listingLibrary(let step):
                self = .readingLibrary(Self.reading(listing: step))
                return
            case .savingLibrary(let step, let done, let total):
                self = .readingLibrary(Self.reading(saving: step, done: done, of: total))
                return
            case .loadingModel:
                self = .readingLibrary(nil)
                return
            case .embedding(let progress, _):
                self = .indexing(progress)
                return
            case .paused(let reason, let progress):
                self = .paused(reason, progress)
                return
            case .readingCreators, .readingText, .describing:
                self = .finishing
                return
            case .readingFaces:
                self = .findingPeople
                return
            default: break
            }
            if stopped {
                self = .stopped
                return
            }
            // After a pass, saved work may be read just before PoolKit clears it, so only resuming relies on it.
            if owesIndex, !ranThisLaunch || leftDuringPass {
                self = .resuming
                return
            }
            switch download {
            case .downloading: self = .downloading(download.fractionCompleted)
            case .waitingForNetwork: self = .waitingForNetwork(download.fractionCompleted)
            default: self = .hidden
            }
        }

        /// The listing fills the first half of the bar and its saving the second, an equal part for each step.
        private static let listing: [LibraryStep] = [.photos, .people, .albums, .namedFaces]
        private static let saving: [LibraryStep] = [.photos, .albums, .events, .places]

        static func reading(listed: Int, of total: Int) -> Double {
            part(.photos, of: listing, done: listed, of: total) / 2
        }

        static func reading(listing step: LibraryStep) -> Double {
            part(step, of: listing, done: 0, of: 1) / 2
        }

        static func reading(saving step: LibraryStep, done: Int, of total: Int) -> Double {
            (1 + part(step, of: saving, done: done, of: total)) / 2
        }

        private static func part(_ step: LibraryStep, of steps: [LibraryStep], done: Int, of total: Int) -> Double {
            let before = Double(steps.firstIndex(of: step) ?? 0)
            return (before + Double(min(done, total)) / Double(max(total, 1))) / Double(steps.count)
        }

        /// Whether the index is still short of the library, so a search may find more later.
        var isIncomplete: Bool {
            switch self {
            case .hidden, .finishing, .findingPeople, .failed: false
            default: true
            }
        }
    }

    /// The pass the sample starts without a tap, once the model is in place and the app is in front.
    enum AutoStart: Equatable {
        /// The first index, or a pass the system took back while the person was away.
        case continuing
        /// The photos added since the last pass.
        case newPhotos

        init?(
            access: Access, failure: Failure?, prepared: Bool, isActive: Bool, running: Bool, indexedBefore: Bool,
            owesIndex: Bool, ranThisLaunch: Bool, leftDuringPass: Bool
        ) {
            // A continued pass is asked for from the foreground, and a failure waits for Try Again.
            guard access.isGranted, failure == nil, prepared, isActive, !running else { return nil }
            if leftDuringPass, owesIndex {
                self = .continuing
                return
            }
            // Saved work from an earlier launch is PoolKit's to resume.
            guard !ranThisLaunch, !owesIndex else { return nil }
            self = indexedBefore ? .newPhotos : .continuing
        }
    }

    /// What the grid and a search are read against; see `stage`.
    struct Stage: Hashable {
        var running: Bool
        var embedded: Int

        init(_ status: IndexStatus) {
            switch status {
            case .readingLibrary, .listingLibrary, .savingLibrary, .loadingModel: (running, embedded) = (true, -1)
            case .embedding(let progress, _): (running, embedded) = (true, progress.embedded / 250 * 250)
            case .ready(let progress), .paused(_, let progress): (running, embedded) = (false, progress.embedded)
            default: (running, embedded) = (false, -1)
            }
        }
    }

    /// What fills the screen under the bar.
    enum Content: Equatable {
        /// Photos access was never asked for: the person starts it.
        case allowAccess
        case noAccess
        case noPhotos(limited: Bool)
        /// Every photo in the library, newest first.
        case library
        case matches(partial: Bool)
        /// A search found nothing yet because the index is still short of the library.
        case indexing(IndexProgress?)
        case noResults

        init(
            access: Access, photoCount: Int?, searching: Bool, results: SearchResults?, bar: Bar, indexed: IndexProgress?
        ) {
            switch access {
            case .notAsked:
                self = .allowAccess
                return
            case .denied:
                self = .noAccess
                return
            case .limited, .full:
                break
            }
            if photoCount == 0 {
                self = .noPhotos(limited: access == .limited)
                return
            }
            guard searching else {
                self = .library
                return
            }
            let progress: IndexProgress? = switch bar {
            case .indexing(let progress), .paused(_, let progress): progress
            default: indexed
            }
            let incomplete = bar.isIncomplete || results?.partial == true || (indexed?.total ?? 0) == 0
            guard let results, !results.matches.isEmpty else {
                self = incomplete ? .indexing(progress) : results == nil ? .matches(partial: false) : .noResults
                return
            }
            self = .matches(partial: results.partial)
        }

        /// Whether the bar shows above it; a screen with no photos stands alone.
        var showsBar: Bool {
            switch self {
            case .allowAccess, .noAccess, .noPhotos: false
            default: true
            }
        }
    }
}

extension PhotoIndexError {
    /// What the sample tells the person; `suggestion` is written for the developer.
    var personMessage: String {
        switch self {
        case .model(.downloadFailed), .download: "The search model didn’t finish downloading. Check your internet connection and try again."
        case .model(.checksumMismatch): "The search model arrived damaged. Try again to download it once more."
        case .source, .indexing(.source): "Photo Search can’t read your photos right now. Check its access in Settings."
        case .protectedData: "Unlock your iPhone to carry on."
        default: "Something went wrong. Try again."
        }
    }
}

/// Every change Photos reports, in order: each one's details are worked out against the fetch the one before it left.
private final class LibraryChanges: NSObject, PHPhotoLibraryChangeObserver, Sendable {
    private let continuation: AsyncStream<PHChange>.Continuation

    private init(continuation: AsyncStream<PHChange>.Continuation) {
        self.continuation = continuation
    }

    static func stream() -> AsyncStream<PHChange> {
        let (stream, continuation) = AsyncStream<PHChange>.makeStream()
        let observer = LibraryChanges(continuation: continuation)
        PHPhotoLibrary.shared().register(observer)
        continuation.onTermination = { _ in PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
        return stream
    }

    func photoLibraryDidChange(_ change: PHChange) {
        continuation.yield(change)
    }
}

/// The newest read of a value read again and again: a read that started earlier and ends later, or one that
/// failed or was cancelled, leaves what was shown.
struct LatestRead<Value: Equatable>: Equatable {
    private(set) var value: Value?
    private var started = 0
    private var shown = 0

    mutating func start() -> Int {
        started += 1
        return started
    }

    mutating func finish(_ read: Int, with value: Value?, cancelled: Bool) {
        guard let value, !cancelled, read > shown else { return }
        shown = read
        self.value = value
    }
}
