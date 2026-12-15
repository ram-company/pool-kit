internal import AVFoundation
public import CoreGraphics
import Foundation
public import Photos
public import PoolPhotoLibraryInternals
@_spi(PoolCLI) public import PoolSources
import Synchronization

/// The Photos library on this device; PhotoKit objects stay inside it and its `PhotoLibraryInternals` seam.
/// Fetching and decoding run off the caller's actor (`@concurrent`), so a host may await them from the main actor.
public struct PhotoLibrarySource: AssetSource {
    @frozen public enum Access: String, Sendable, Codable {
        case authorized, limited, denied, restricted, notDetermined
    }

    public static let sourceID = "photos"
    public var id: String { Self.sourceID }

    /// Whether a thumbnail missing on this device may be fetched from iCloud.
    public var fetchesFromICloud: Bool
    /// What the host has of the interfaces macOS does not document; nil reads through PhotoKit alone.
    let internals: (any PhotoLibraryInternals)?
    /// What loads every picture, file and video the source reads: viewing, indexing and text reading alike.
    public let images: any ImageLoading
    /// Bounded cache of `PHAsset` handles prefetched per page during indexing and jobs.
    let assetCache: AssetCache<PHAsset>

    /// PhotoKit alone; the other initialiser also takes what the host has of undocumented interfaces.
    /// `images` loads every picture: pass `.photoKit(manager)` to share an app's own image manager.
    public init(fetchesFromICloud: Bool = true, images: some ImageLoading = PhotoKitImageLoader()) {
        self.init(fetchesFromICloud: fetchesFromICloud, internals: nil, images: images)
    }

    public init(fetchesFromICloud: Bool, internals: (any PhotoLibraryInternals)?, images: some ImageLoading = PhotoKitImageLoader()) {
        self.init(fetchesFromICloud: fetchesFromICloud, internals: internals, images: images, library: .photoKit)
    }

    init(fetchesFromICloud: Bool, internals: (any PhotoLibraryInternals)?, images: any ImageLoading, library: LibraryProbe) {
        self.fetchesFromICloud = fetchesFromICloud
        self.internals = internals
        self.images = images
        self.library = library
        assetCache = AssetCache()
    }

    /// What the source asks the system about the library: the person's access, and whether it can be read now.
    struct LibraryProbe: Sendable {
        var access: @Sendable () -> Access
        var isAvailable: @Sendable () -> Bool

        static let photoKit = LibraryProbe(access: { PhotoLibrarySource.access }, isAvailable: { PHPhotoLibrary.shared().unavailabilityReason == nil })
    }

    let library: LibraryProbe

    public static var access: Access {
        Access(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    /// Shows the system prompt when access was never decided, so call it only where the person asked for it.
    public static func requestAccess() async -> Access {
        Access(await PHPhotoLibrary.requestAuthorization(for: .readWrite))
    }

    /// Full access, or access to the photos the person selected (`limited`), where every read is scoped to the selection.
    public func requireAccess() throws(SourceError) {
        if let failure = library.access().readFailure { throw .access(failure) }
    }

    /// Changing the library and reading it through `internals` need full access.
    func requireFullAccess() throws(SourceError) {
        if let failure = library.access().fullAccessFailure { throw .access(failure) }
    }

    /// `internals` while there is full access: they read Photos' own files, which no selection scopes.
    var fullAccessInternals: (any PhotoLibraryInternals)? {
        library.access().fullAccessFailure == nil ? internals : nil
    }

    /// How many photos and videos this app can read now: the selection under `limited`, the whole
    /// library under full access, none otherwise. Never prompts.
    public static func readableCount() async -> Int {
        guard access.readFailure == nil else { return 0 }
        return await Task { @concurrent in PHAsset.fetchAssets(with: listingOptions()).count }.value
    }


    public func assets() async throws(SourceError) -> [PhotoRecord] {
        try await assets(reusing: [:])
    }

    public func assets(reusing stored: [String: StoredDetails]) async throws(SourceError) -> [PhotoRecord] {
        try requireAccess()
        let isAvailable = library.isAvailable
        return try await Self.listing { stop in Self.whileAvailable(isAvailable) { Self.records(reusing: stored, stop: stop) } }.get()
    }

    /// Under `limited`, the selection: what PhotoKit lets this app read among the photos the index lists.
    /// An unavailable library is withheld: it lists nothing, which must not read as an empty selection.
    public func readable() async -> ReadablePhotos {
        switch library.access() {
        case .authorized: library.isAvailable() ? .all : .withheld(Self.unavailable)
        case .limited: await Self.selection(isAvailable: library.isAvailable)
        case .denied: .withheld(.access(.denied))
        case .restricted: .withheld(.access(.restricted))
        case .notDetermined: .withheld(.access(.notDetermined))
        }
    }

    static let unavailable = SourceError.unreadable("The Photos library is not available now.")

    /// An unavailable library lists nothing, so a read counts only when the library was available before and after it.
    static func whileAvailable<T>(_ isAvailable: () -> Bool, _ read: () -> T) -> Result<T, SourceError> {
        guard isAvailable() else { return .failure(unavailable) }
        let value = read()
        return isAvailable() ? .success(value) : .failure(unavailable)
    }

    /// A flag a listing checks between photos, set once its caller is cancelled.
    final class ListingStop: Sendable {
        private let stopped = Atomic(false)

        var isSet: Bool { stopped.load(ordering: .relaxed) }

        func set() { stopped.store(true, ordering: .relaxed) }

        /// For `enumerateObjects`: true, with the enumeration told to end, once the flag is set.
        func ends(_ halt: UnsafeMutablePointer<ObjCBool>) -> Bool {
            guard isSet else { return false }
            halt.pointee = true
            return true
        }
    }

    static let stopped = SourceError.unreadable("The listing was stopped before it ended.")

    /// Runs `read` off the caller's actor. A cancelled caller sets the flag `read` checks, and the read answers as stopped, never as a shorter list.
    static func listing<T: Sendable>(_ read: @escaping @Sendable (ListingStop) -> Result<T, SourceError>) async -> Result<T, SourceError> {
        let stop = ListingStop()
        let result = await withTaskCancellationHandler {
            await Task { @concurrent in read(stop) }.value
        } onCancel: {
            stop.set()
        }
        return stop.isSet ? .failure(stopped) : result
    }

    private static func selection(isAvailable: @escaping @Sendable () -> Bool) async -> ReadablePhotos {
        let selected = await listing { stop in
            whileAvailable(isAvailable) {
                let assets = PHAsset.fetchAssets(with: listingOptions())
                var ids = Set<String>(minimumCapacity: assets.count)
                assets.enumerateObjects { asset, _, halt in
                    if !stop.ends(halt) { ids.insert(asset.localIdentifier) }
                }
                return ids
            }
        }
        return switch selected {
        case .success(let ids): .only(ids)
        case .failure(let error): .withheld(error)
        }
    }

    /// The photos and videos the index lists, hidden ones left out.
    static func listingOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue,
        )
        return options
    }

    /// Photos named between two counts a listing reports.
    static var countEvery: Int { 500 }

    /// With `chunk`, newest first, each run of photos handed over as it is read: a short first run, so a pass has
    /// photos to start on at once, then longer ones.
    private static func records(
        reusing stored: [String: StoredDetails], stop: ListingStop, listed: (@Sendable (Int) -> Void)? = nil,
        chunk: (@Sendable (ListingChunk) -> Void)? = nil,
    ) -> [PhotoRecord] {
        let options = listingOptions()
        // A first sync reads every photo's caption and keywords: one fetch for all, not one per photo.
        if #available(macOS 27, iOS 27, visionOS 27, *), stored.isEmpty { options.prefetchAssetExtendedMetadata = true }
        if chunk != nil { options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)] }
        let assets = PHAsset.fetchAssets(with: options)
        var records = [PhotoRecord]()
        records.reserveCapacity(assets.count)
        var handed = 0, run = firstChunk
        assets.enumerateObjects { asset, _, halt in
            guard !stop.ends(halt) else { return }
            records.append(PhotoRecord(asset, stored: stored[asset.localIdentifier]))
            if records.count.isMultiple(of: countEvery) { listed?(records.count) }
            if let chunk, records.count - handed == run {
                chunk(ListingChunk(records: Array(records[handed...]), isAhead: false))
                (handed, run) = (records.count, laterChunks)
            }
        }
        if let chunk, handed < records.count, !stop.isSet { chunk(ListingChunk(records: Array(records[handed...]), isAhead: false)) }
        listed?(records.count)
        return records
    }

    /// The photos of a chunked listing's first run and of each later one.
    static var firstChunk: Int { 256 }
    static var laterChunks: Int { 1_024 }

    /// The newest photos `start` names, up to `ListingStart.limit`, handed over in runs before the listing is read.
    private static func ahead(_ start: ListingStart, reusing stored: [String: StoredDetails], stop: ListingStop, chunk: @escaping @Sendable (ListingChunk) -> Void) {
        let options = listingOptions()
        if #available(macOS 27, iOS 27, visionOS 27, *), stored.isEmpty { options.prefetchAssetExtendedMetadata = true }
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [options.predicate, predicate(for: start)].compactMap(\.self))
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = ListingStart.limit
        var run = [PhotoRecord]()
        PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, halt in
            guard !stop.ends(halt) else { return }
            run.append(PhotoRecord(asset, stored: stored[asset.localIdentifier]))
            if run.count == firstChunk {
                chunk(ListingChunk(records: run, isAhead: true))
                run.removeAll(keepingCapacity: true)
            }
        }
        if !run.isEmpty, !stop.isSet { chunk(ListingChunk(records: run, isAhead: true)) }
    }

    /// `start` in the keys a fetch of assets may filter by: `creationDate`, `isFavorite`, `mediaType` and `mediaSubtypes`.
    static func predicate(for start: ListingStart) -> NSPredicate {
        var parts = [NSPredicate]()
        if let from = start.from { parts.append(NSPredicate(format: "creationDate >= %@", from as NSDate)) }
        if let to = start.to { parts.append(NSPredicate(format: "creationDate < %@", to as NSDate)) }
        if start.favoritesOnly { parts.append(NSPredicate(format: "isFavorite == YES")) }
        let live = PHAssetMediaSubtype.photoLive.rawValue, screenshot = PHAssetMediaSubtype.photoScreenshot.rawValue
        if start.excludesScreenshots { parts.append(NSPredicate(format: "(mediaSubtypes & %d) == 0", screenshot)) }
        let kinds = start.kinds.sorted { $0.rawValue < $1.rawValue }.map { kind in
            switch kind {
            case .photo: NSPredicate(format: "mediaType == %d AND (mediaSubtypes & %d) == 0", PHAssetMediaType.image.rawValue, live)
            case .live: NSPredicate(format: "mediaType == %d AND (mediaSubtypes & %d) != 0", PHAssetMediaType.image.rawValue, live)
            case .video: NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
            case .screenshot: NSPredicate(format: "(mediaSubtypes & %d) != 0", screenshot)
            case .screenRecording: NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.videoScreenRecording.rawValue)
            }
        }
        if !kinds.isEmpty { parts.append(NSCompoundPredicate(orPredicateWithSubpredicates: kinds)) }
        return NSCompoundPredicate(andPredicateWithSubpredicates: parts)
    }

    public func albums() async throws(SourceError) -> [PhotoAlbum] {
        try requireAccess()
        let isAvailable = library.isAvailable
        return try await Self.listing { stop in Self.whileAvailable(isAvailable) { Self.albumList(stop: stop) } }.get()
    }

    /// User and shared albums, and the two smart albums no filter covers: Selfies and Recently Saved.
    private static func albumList(stop: ListingStop) -> [PhotoAlbum] {
        var albums = [PhotoAlbum]()
        func add(_ collections: PHFetchResult<PHAssetCollection>, kind: PhotoAlbum.Kind) {
            collections.enumerateObjects { collection, _, halt in
                guard !stop.ends(halt) else { return }
                var ids = [String]()
                PHAsset.fetchAssets(in: collection, options: nil).enumerateObjects { asset, _, halt in
                    if !stop.ends(halt) { ids.append(asset.localIdentifier) }
                }
                // An empty album of the person's own is still one to put photos into; the others are noise when empty.
                guard !ids.isEmpty || kind == .album else { return }
                albums.append(PhotoAlbum(id: collection.localIdentifier, title: collection.localizedTitle ?? "", kind: kind, photoIDs: ids))
            }
        }
        add(PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil), kind: .album)
        add(PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil), kind: .shared)
        add(PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumSelfPortraits, options: nil), kind: .smart)
        add(PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumRecentlyAdded, options: nil), kind: .smart)
        return albums
    }

    public func people() async throws(SourceError) -> [PhotoAlbum]? {
        try requireAccess()
        guard let internals = fullAccessInternals else { return nil }
        return await Task { @concurrent in
            guard let faces = internals.namedFaces() else { return nil }
            var people = [String: PhotoAlbum]()
            for face in faces {
                people[face.person, default: PhotoAlbum(id: face.person, title: face.name, kind: face.isOwner ? .me : .person, photoIDs: [])].photoIDs.append(face.photo)
            }
            return Array(people.values)
        }.value
    }

    public func namedFaces() async throws(SourceError) -> [NamedFace]? {
        try requireAccess()
        guard let internals = fullAccessInternals else { return nil }
        return await Task { @concurrent in internals.namedFaces() }.value
    }

    // MARK: Images

    private static let loadTimeout = Duration.seconds(15)

    public var hasRemoteStore: Bool { true }
    public var hasRemoteLane: Bool { fetchesFromICloud }

    /// Photos gives captions, keywords and ratings from macOS 27, iOS 27 and visionOS 27.
    public var readsDetails: Bool { ListingFields.current == .captionsAndRatings }

    /// Whether the people named in Photos can be read. Needs Photos access to answer.
    public var readsNamedPeople: Bool {
        fullAccessInternals?.readsPeopleDatabase == true
    }

    /// Whether this host can read which app made a photo; without it `creator` answers `.unreadable`.
    public var readsCreators: Bool { fullAccessInternals != nil }

    /// Whether indexing reads Photos' small copies from disk; without Full Disk Access it asks
    /// PhotoKit for every photo and waits whenever Photos is busy. Needs Photos access to answer.
    public var readsCopiesFromDisk: Bool {
        fullAccessInternals?.readsLibraryFiles == true
    }

    /// `asset` at the size its loader will find: PhotoKit's knows the photo as it is now, another loader goes by the record.
    /// It may wait for as long as Photos is busy, so callers ask within a time limit.
    func sized(_ asset: PhotoRecord) async -> PhotoRecord {
        await (images as? any CurrentPhotos)?.current(asset) ?? asset
    }

    /// Whether indexing may read Photos' own small copies first: they are PhotoKit's pixels, so only for PhotoKit's loader.
    var readsLibraryCopies: Bool { images is PhotoKitImageLoader }

    /// The loader, finding iCloud's smaller copies through the internals when it is PhotoKit's.
    var loader: any ImageLoading {
        guard let photoKit = images as? PhotoKitImageLoader else { return images }
        return photoKit.reading(with: fullAccessInternals)
    }

    /// Local: the copy Photos keeps on disk, read as a file; else through the loader the full-quality
    /// copy, then the quick one Photos keeps (milliseconds each, as the Pool app indexes).
    /// Remote: the small iCloud copy, never the original (about two seconds).
    @concurrent
    public func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage? {
        switch lane {
        case .local:
            switch readsLibraryCopies ? fullAccessInternals?.libraryCopy(for: asset, side: side) : nil {
            case .image(let image): return image
            case .skipped: return nil
            case .notHeld, nil: break
            }
            if let photoKit = loader as? PhotoKitImageLoader {
                // The lookup and the full request share one 5 s wait, as they did before the lookup was its own step.
                let deadline = ContinuousClock.now + .seconds(5)
                guard let resolved = try await resolvedAsset(asset.id, timeout: .seconds(5)) else { return nil }
                let sized = PhotoKitImageLoader.sized(asset, by: resolved)
                let size = AssetSources.indexingTargetSize(width: sized.pixelWidth, height: sized.pixelHeight, side: side)
                guard size.width > 0 else { return nil }
                let left = deadline - .now
                if left > .zero, let image = try? await indexingImage(for: resolved, size: size, stage: .localFull, timeout: left, photoKit: photoKit) {
                    return image
                }
                guard !Task.isCancelled else { return nil }
                return try await indexingImage(for: resolved, size: size, stage: .localQuick, timeout: .seconds(2), photoKit: photoKit)
            }
            if let image = try? await indexingImage(for: asset, side: side, stage: .localFull, timeout: .seconds(5)) { return image }
            guard !Task.isCancelled else { return nil }
            return try await indexingImage(for: asset, side: side, stage: .localQuick, timeout: .seconds(2))
        case .remote:
            guard fetchesFromICloud else { return nil }
            return try await indexingImage(for: asset, side: side, stage: .iCloud, timeout: .seconds(30))
        }
    }

    public enum FetchStage: String, Sendable, CaseIterable {
        case localFull, localQuick, iCloud
    }

    /// One fetch path on its own, for the indexing lanes and benchmarks. A photo the library no longer
    /// gives (it left the selection, or was deleted) throws, so it stays pending: the next listing
    /// drops it, or a pass indexes it once the person selects it again.
    @concurrent
    public func indexingImage(for asset: PhotoRecord, side: CGFloat, stage: FetchStage, timeout: Duration) async throws(LoadTimedOut) -> CGImage? {
        let loader = loader
        if let photoKit = loader as? PhotoKitImageLoader {
            switch try await Self.within(timeout, { [self] () async throws(ImageFailure) in
                guard let resolved = await resolvedAsset(asset.id) else { throw .missing }
                let sized = PhotoKitImageLoader.sized(asset, by: resolved)
                let size = AssetSources.indexingTargetSize(width: sized.pixelWidth, height: sized.pixelHeight, side: side)
                guard size.width > 0 else { throw .unreadable("Photos lists it with no pixels.") }
                return try await photoKit.image(for: resolved, request: Self.indexingRequest(size: size, stage: stage))
            }) {
            case .success(let image): return image
            case .failure(.missing), .failure(.timedOut): throw LoadTimedOut()
            case .failure, nil: return nil
            }
        }
        switch try await Self.within(timeout, { [self] () async throws(ImageFailure) in
            let asset = await sized(asset)
            let size = AssetSources.indexingTargetSize(width: asset.pixelWidth, height: asset.pixelHeight, side: side)
            guard size.width > 0 else { throw .unreadable("Photos lists it with no pixels.") }
            return try await loader.image(for: asset, request: Self.indexingRequest(size: size, stage: stage))
        }) {
        case .success(let image): return image
        // Gone, or not answered in time: a later pass tries again.
        case .failure(.missing), .failure(.timedOut): throw LoadTimedOut()
        case .failure, nil: return nil
        }
    }

    private func indexingImage(
        for asset: PHAsset, size: CGSize, stage: FetchStage, timeout: Duration, photoKit: PhotoKitImageLoader,
    ) async throws(LoadTimedOut) -> CGImage? {
        let request = Self.indexingRequest(size: size, stage: stage)
        switch try await Self.within(timeout, { () async throws(ImageFailure) in
            try await photoKit.image(for: asset, request: request)
        }) {
        case .success(let image): return image
        case .failure(.missing), .failure(.timedOut): throw LoadTimedOut()
        case .failure, nil: return nil
        }
    }

    private static func indexingRequest(size: CGSize, stage: FetchStage) -> ImageRequest {
        switch stage {
        case .localFull: ImageRequest(size: size)
        case .localQuick: ImageRequest(size: size, delivery: .quick, resizesExactly: false)
        case .iCloud: ImageRequest(size: size, allowsNetwork: true)
        }
    }

    /// Local: the video file on this device. Remote: the loader's smallest rendition from iCloud.
    @concurrent
    public func videoFrames(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> [VideoFrame] {
        guard asset.kind == .video, lane == .local || fetchesFromICloud else { return [] }
        let loader = loader
        let network = lane == .remote
        switch try await Self.within(network ? .seconds(60) : .seconds(15), { [self] () async throws(ImageFailure) in
            if let photoKit = loader as? PhotoKitImageLoader {
                guard let resolved = await resolvedAsset(asset.id) else { throw .missing }
                return try await photoKit.videoFile(for: resolved, allowsNetwork: network)
            }
            return try await loader.videoFile(for: asset, allowsNetwork: network)
        }) {
        case .success(let url):
            return await VideoSampler.frames(
                from: AVURLAsset(url: url), duration: asset.duration, width: asset.pixelWidth, height: asset.pixelHeight, side: side,
            )
        case .failure(.missing), .failure(.timedOut): throw LoadTimedOut()
        case .failure, nil: return []
        }
    }

    /// Photos only: a video's original is far too large to download for one attribute.
    @concurrent
    public func creator(for id: String, network: Bool) async -> CreatorRead {
        // Not found is also a lookup given up on or a library that answered nothing: never final.
        guard let asset = await resolvedAsset(id) else { return .unreadable }
        guard asset.mediaType == .image else { return .none }
        // Nothing is downloaded for an attribute this host cannot read; `readsCreators` says so first.
        guard let internals = fullAccessInternals else { return .unreadable }
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = network && fetchesFromICloud
        let timeout: Duration = options.isNetworkAccessAllowed ? .seconds(60) : .seconds(5)
        let url: URL? = try? await Self.answer(timeout: timeout) { finish in
            asset.requestContentEditingInput(with: options) { input, _ in finish(input?.fullSizeImageURL) }
        } cancel: { id in
            asset.cancelContentEditingInputRequest(id)
        }
        guard let url else { return .unreadable }
        return internals.creator(ofOriginalAt: url)
    }

    @concurrent
    public func videoFrame(for asset: PhotoRecord, at time: Duration, longSide: CGFloat) async -> CGImage? {
        let loader = loader
        guard case .success(let url)? = try? await Self.within(.seconds(60), { () async throws(ImageFailure) in
            try await loader.videoFile(for: asset, allowsNetwork: true)
        }) else { return nil }
        return await VideoSampler.frame(at: url, time: time, longSide: longSide)
    }

    /// Downloads from iCloud when needed.
    @concurrent
    public func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        try await viewingImage(for: asset, longSide: longSide, network: true, timeout: .seconds(120))
    }

    /// What Photos keeps on this device, without the network: a few seconds at most.
    @concurrent
    public func localImage(for asset: PhotoRecord, longSide: CGFloat) async -> CGImage? {
        try? await viewingImage(for: asset, longSide: longSide, network: false, timeout: .seconds(3))
    }

    @concurrent
    public func onDeviceImage(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        try await viewingImage(for: asset, longSide: longSide, network: false, timeout: .seconds(120))
    }

    /// Prepares through the loader the pictures `localImage` will ask for at `longSide`.
    public func startPreheating(_ photos: [PhotoRecord], longSide: CGFloat) {
        for (request, photos) in Self.viewingGroups(photos, longSide: longSide) { images.startPreheating(photos, request: request) }
    }

    public func stopPreheating(_ photos: [PhotoRecord], longSide: CGFloat) {
        for (request, photos) in Self.viewingGroups(photos, longSide: longSide) { images.stopPreheating(photos, request: request) }
    }

    public func stopPreheating() {
        images.stopPreheating()
    }

    /// The photos by the request a viewer makes for them on this device, each group in the order given.
    private static func viewingGroups(_ photos: [PhotoRecord], longSide: CGFloat) -> [ImageRequest: [PhotoRecord]] {
        Dictionary(grouping: photos.compactMap { photo in viewingRequest(for: photo, longSide: longSide, network: false).map { ($0, photo) } }, by: \.0)
            .mapValues { $0.map(\.1) }
    }

    /// The picture fitted inside `longSide`, never enlarged; nil for a photo listed with no pixels.
    private static func viewingRequest(for asset: PhotoRecord, longSide: CGFloat, network: Bool) -> ImageRequest? {
        let width = CGFloat(asset.pixelWidth), height = CGFloat(asset.pixelHeight)
        guard width > 0, height > 0 else { return nil }
        let scale = min(longSide / max(width, height), 1)
        return ImageRequest(size: CGSize(width: (width * scale).rounded(), height: (height * scale).rounded()), allowsNetwork: network)
    }

    private func viewingImage(for asset: PhotoRecord, longSide: CGFloat, network: Bool, timeout: Duration) async throws(ImageFailure) -> CGImage {
        let loader = loader
        let answer: Result<CGImage, ImageFailure>?
        do {
            answer = try await Self.within(timeout) { [self] () async throws(ImageFailure) in
                if let photoKit = loader as? PhotoKitImageLoader {
                    guard let resolved = await resolvedAsset(asset.id) else { throw .missing }
                    let sized = PhotoKitImageLoader.sized(asset, by: resolved)
                    guard let request = Self.viewingRequest(for: sized, longSide: longSide, network: network) else {
                        throw .unreadable("Photos lists it with no pixels.")
                    }
                    return try await photoKit.image(for: resolved, request: request)
                }
                let asset = await sized(asset)
                guard let request = Self.viewingRequest(for: asset, longSide: longSide, network: network) else { throw .unreadable("Photos lists it with no pixels.") }
                return try await loader.image(for: asset, request: request)
            }
        } catch {
            throw .timedOut
        }
        guard let answer else { throw .cancelled }
        return try answer.get()
    }

    /// Every resource of each photo counted, so a Live Photo's video and an edit's files are in. Photos says a
    /// resource's size from macOS, iOS and visionOS 27; a photo with a resource it cannot size, or before 27, is
    /// left out. Read in chunks, so a cancelled caller stops at the next one and no lookup slot is held long.
    public func byteSizes(of assets: [PhotoRecord]) async -> [String: Int] {
        guard #available(macOS 27, iOS 27, visionOS 27, *) else { return [:] }
        let ids = assets.filter { $0.source == id }.map(\.id)
        var sizes = [String: Int]()
        for start in stride(from: 0, to: ids.count, by: 1_000) {
            if Task.isCancelled { break }
            let chunk = Array(ids[start..<min(start + 1_000, ids.count)])
            let read = await Self.lookUp {
                var sizes = [String: Int]()
                PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil).enumerateObjects { asset, _, _ in
                    let resources = PHAssetResource.assetResources(for: asset)
                    let known = resources.compactMap(\.dataSize)
                    if !resources.isEmpty, known.count == resources.count { sizes[asset.localIdentifier] = known.reduce(0, +) }
                }
                return sizes
            }
            sizes.merge(read ?? [:]) { first, _ in first }
        }
        return sizes
    }

    static func fetch(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    static func fetchBatch(_ ids: [String]) -> [String: PHAsset] {
        guard !ids.isEmpty else { return [:] }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var result = [String: PHAsset](minimumCapacity: fetched.count)
        fetched.enumerateObjects { asset, _, _ in result[asset.localIdentifier] = asset }
        return result
    }

    static func fetched(_ id: String) async -> PHAsset? {
        await lookUp { fetch(id) } ?? nil
    }

    func resolvedAsset(_ id: String) async -> PHAsset? {
        if let cached = assetCache.get(id, revision: changeRevision) { return cached }
        return await Self.fetched(id)
    }

    func resolvedAsset(_ id: String, timeout: Duration) async throws(LoadTimedOut) -> PHAsset? {
        if let cached = assetCache.get(id, revision: changeRevision) { return cached }
        switch try await Self.within(timeout, { () async throws(ImageFailure) in
            guard let asset = await Self.fetched(id) else { throw .missing }
            return asset
        }) {
        case .success(let asset): return asset
        case .failure(.missing), .failure(.timedOut): throw LoadTimedOut()
        case .failure, nil: return nil
        }
    }

    /// Lookups inside Photos at once: a stalled Photos holds at most this many threads, and a healthy one answers each almost at once.
    static let lookupLimit = 4

    static let lookups = makeLookups()

    static func makeLookups() -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = lookupLimit
        queue.qualityOfService = .utility
        return queue
    }

    /// `read` on `lookups`, off Swift's pool: it blocks for as long as Photos is busy, and blocked threads of the pool would starve every task.
    /// nil once the caller is cancelled; a lookup cancelled while it waits for a slot never runs `read`.
    static func lookUp<T: Sendable>(on lookups: OperationQueue = lookups, _ read: @escaping @Sendable () -> T) async -> T? {
        try? await answer(timeout: nil) { finish in
            let operation = BlockOperation { finish(read()) }
            lookups.addOperation(operation)
            return operation
        } cancel: { $0.cancel() }
    }

    /// `load`'s answer, or nil once the caller is cancelled; throws when `timeout` passes first, and the load is cancelled then.
    /// Neither waits for the load, so one blocked in a synchronous call is left behind.
    static func within<T: Sendable>(
        _ timeout: Duration, _ load: @escaping @Sendable () async throws(ImageFailure) -> T,
    ) async throws(LoadTimedOut) -> Result<T, ImageFailure>? {
        try await answer(timeout: timeout) { finish in
            Task {
                do throws(ImageFailure) { finish(.success(try await load())) } catch { finish(.failure(error)) }
            }
        } cancel: { $0.cancel() }
    }

    /// Bridges a PhotoKit request that answers through a callback: returns its first final answer,
    /// nil on cancellation, and throws when a timeout passes first; the request is cancelled then.
    /// PhotoKit may call back twice or, after a cancel, not at all; this resumes exactly once.
    static func answer<ID: Sendable, Value: Sendable>(
        timeout: Duration?,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        start: (@escaping @Sendable (Value?) -> Void) -> ID,
        cancel: @escaping @Sendable (ID) -> Void,
    ) async throws(LoadTimedOut) -> Value? {
        let state = Mutex<(continuation: CheckedContinuation<Value?, Never>?, id: ID?, timer: Task<Void, Never>?, ending: AnswerEnding?)>((nil, nil, nil, nil))
        let finish: @Sendable (Value?, AnswerEnding) -> Void = { value, ending in
            let (continuation, id) = state.withLock { state in
                defer { state.continuation = nil }
                if state.continuation != nil { state.ending = ending }
                return (state.continuation, state.id)
            }
            guard let continuation else { return }
            // A request that answered is over; only one given up on is still running.
            if ending != .answered, let id { cancel(id) }
            continuation.resume(returning: value)
        }
        let value: Value? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.withLock { $0.continuation = continuation }
                guard !Task.isCancelled else { return finish(nil, .cancelled) }
                // Armed only now: a deadline that passed before the continuation was in place would be lost.
                let timer = timeout.map { timeout in Task {
                    guard (try? await sleep(timeout)) != nil else { return }
                    finish(nil, .timedOut)
                } }
                state.withLock { $0.timer = timer }
                let id = start { finish($0, .answered) }
                // Given up on before the id was known: nothing has cancelled the request yet.
                let abandoned = state.withLock { state in
                    state.id = id
                    return state.ending == .cancelled || state.ending == .timedOut
                }
                if abandoned { cancel(id) }
            }
        } onCancel: {
            finish(nil, .cancelled)
        }
        let (timer, ending) = state.withLock { ($0.timer, $0.ending) }
        timer?.cancel()
        if ending == .timedOut { throw LoadTimedOut() }
        return value
    }
}

/// How a bridged request ended: PhotoKit answered, or the caller stopped waiting for it.
private enum AnswerEnding { case answered, cancelled, timedOut }

extension PhotoLibrarySource {
    /// Fires when the library changes (iCloud downloads, new photos, edits, the person's selection,
    /// the picker closing), so a host that keeps the index current can start a pass at once instead of waiting.
    public static func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = ChangeObserver(continuation: continuation)
        ChangeObserver.live.withLock { _ = $0.insert(observer) }
        PHPhotoLibrary.shared().register(observer)
        continuation.onTermination = { _ in
            PHPhotoLibrary.shared().unregisterChangeObserver(observer)
            ChangeObserver.live.withLock { _ = $0.remove(observer) }
        }
        return stream
    }

    /// Counted from zero by one change observer, registered the first time the library can be read. Without
    /// access it is -1, so what was read under a grant never passes for current once the grant is gone.
    public var changeRevision: Int {
        guard library.access().readFailure == nil else { return -1 }
        return LibraryRevision.shared.value
    }
}

/// The library's change count, raised as PhotoKit reports a change, before anyone awaits it.
final class LibraryRevision: NSObject, PHPhotoLibraryChangeObserver, Sendable {
    static let shared: LibraryRevision = {
        let revision = LibraryRevision()
        PHPhotoLibrary.shared().register(revision)
        return revision
    }()

    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }

    func advance() { count.withLock { $0 += 1 } }

    func photoLibraryDidChange(_ changeInstance: PHChange) { advance() }
}

final class ChangeObserver: NSObject, PHPhotoLibraryChangeObserver, Sendable {
    static let live = Mutex(Set<ChangeObserver>())
    let continuation: AsyncStream<Void>.Continuation

    init(continuation: AsyncStream<Void>.Continuation) {
        self.continuation = continuation
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        continuation.yield()
    }

    /// Fires every live stream, as a change PhotoKit reports does.
    static func announce() {
        for observer in live.withLock({ $0 }) { observer.continuation.yield() }
    }
}

extension PhotoLibrarySource.Access {
    /// Why reading and indexing are refused, or nil: they need full access or a selection.
    var readFailure: SourceError.AccessFailure? {
        switch self {
        case .authorized, .limited: nil
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        }
    }

    /// Why changes and the undocumented interfaces are refused, or nil: they need full access.
    var fullAccessFailure: SourceError.AccessFailure? {
        self == .limited ? .limited : readFailure
    }

    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized: self = .authorized
        case .limited: self = .limited
        case .denied: self = .denied
        case .restricted: self = .restricted
        case .notDetermined: self = .notDetermined
        @unknown default: self = .denied
        }
    }
}

extension PhotoLibrarySource {
    /// The record this source lists for a photo, keyed and signed as the index keys it.
    /// Its caption, keywords and rating are left empty: Photos looks them up one photo at a time.
    ///
    /// Use it to load a photo's pictures through `PhotoIndex` before the index has listed it,
    /// such as a photo taken since the last indexing.
    public static func record(for asset: PHAsset) -> PhotoRecord {
        PhotoRecord(asset, stored: nil, readsDetails: false)
    }
}

extension PhotoRecord {
    init(_ asset: PHAsset, stored: StoredDetails?, readsDetails: Bool = true) {
        let kind: PhotoKind = switch asset.mediaType {
        case .video: .video
        default: asset.mediaSubtypes.contains(.photoLive) ? .live : .photo
        }
        let subtypes = asset.mediaSubtypes
        var traits = PhotoTraits()
        let map: [(PHAssetMediaSubtype, PhotoTraits)] = [
            (.photoLive, .live), (.photoDepthEffect, .portrait), (.photoPanorama, .panorama), (.photoHDR, .hdr),
            (.videoHighFrameRate, .sloMo), (.videoTimelapse, .timelapse), (.videoCinematic, .cinematic),
            (.spatialMedia, .spatial), (.videoScreenRecording, .screenRecording),
        ]
        for (subtype, trait) in map where subtypes.contains(subtype) { traits.insert(trait) }
        if asset.burstIdentifier != nil { traits.insert(.burst) }
        if asset.adjustmentsState == .userAdjusted { traits.insert(.edited) }
        var contentType: String?, addedDate: Date?
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            contentType = asset.contentType.identifier
            addedDate = asset.addedDate
        }
        var caption: String?, keywords = [String](), rating: Int?
        // Editing a caption, keyword or rating moves the modification date, so an unmoved date
        // means the stored ones still hold.
        if let stored, let then = stored.modificationDate, let now = asset.modificationDate, abs(then.timeIntervalSince(now)) < 0.001 {
            caption = stored.caption
            keywords = stored.keywords
            rating = stored.rating
        } else if readsDetails, #available(macOS 27, iOS 27, visionOS 27, *) {
            caption = asset.extendedMetadata.caption.flatMap { $0.isEmpty ? nil : $0 }
            keywords = asset.extendedMetadata.keywords
            rating = asset.rating == .unset ? nil : asset.rating.rawValue
        }
        let isScreenshot = subtypes.contains(.photoScreenshot)
        self.init(
            id: asset.localIdentifier,
            source: PhotoLibrarySource.sourceID,
            // Favorites and albums move only the modification date. An edit or a revert moves the
            // adjustment timestamp, also when it keeps the size (a filter, Clean Up).
            contentSignature: PhotoLibrarySignature.make(width: asset.pixelWidth, height: asset.pixelHeight, editDate: asset.adjustmentTimestamp),
            creationDate: asset.creationDate,
            modificationDate: asset.modificationDate,
            location: asset.location.map {
                Coordinate(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
            },
            kind: kind,
            isScreenshot: isScreenshot,
            isFavorite: asset.isFavorite,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            duration: Duration(seconds: asset.duration) ?? .zero,
            traits: traits,
            contentType: contentType,
            caption: caption,
            keywords: keywords,
            rating: rating,
            addedDate: addedDate,
        )
    }
}

extension PhotoLibrarySource: CountedListing {
    package func listingCount() async -> Int {
        guard library.access().readFailure == nil else { return 0 }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: PHAsset.fetchAssets(with: Self.listingOptions()).count) }
        }
    }

    package func assets(reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void) async throws(SourceError) -> [PhotoRecord] {
        try requireAccess()
        let isAvailable = library.isAvailable
        return try await Self.listing { stop in Self.whileAvailable(isAvailable) { Self.records(reusing: stored, stop: stop, listed: listed) } }.get()
    }
}

extension PhotoLibrarySource: ChunkedListing {
    package func assets(
        reusing stored: [String: StoredDetails], listed: @escaping @Sendable (Int) -> Void, startingWith start: ListingStart?,
        chunk: @escaping @Sendable (ListingChunk) -> Void,
    ) async throws(SourceError) -> [PhotoRecord] {
        try requireAccess()
        let isAvailable = library.isAvailable
        return try await Self.listing { stop in
            Self.whileAvailable(isAvailable) {
                if let start, !start.isEmpty { Self.ahead(start, reusing: stored, stop: stop, chunk: chunk) }
                return Self.records(reusing: stored, stop: stop, listed: listed, chunk: chunk)
            }
        }.get()
    }
}

extension PhotoLibrarySource: BatchAssetLookup {
    package func prefetchAssets(ids: [String], for kind: PrefetchKind) async {
        guard images is PhotoKitImageLoader, !ids.isEmpty else { return }
        if kind == .indexing, readsCopiesFromDisk { return }
        // Read before the fetch: handles fetched across a change are kept under the revision before it, so never used.
        let revision = changeRevision
        let missing = ids.filter { assetCache.get($0, revision: revision) == nil }
        guard !missing.isEmpty else { return }
        for start in stride(from: 0, to: missing.count, by: 256) {
            if Task.isCancelled { break }
            let chunk = Array(missing[start..<min(start + 256, missing.count)])
            guard case .success(let batch)? = try? await Self.within(.seconds(5), { () async throws(ImageFailure) in
                await Self.lookUp { Self.fetchBatch(chunk) } ?? [:]
            }) else { break }
            assetCache.insert(batch, revision: revision)
        }
    }

    package func clearPrefetchedAssets() {
        assetCache.clear()
    }
}

/// Bounded per-source cache of `PHAsset` handles prefetched for the current indexing or job page.
/// Avoids repeating single-ID `PHAsset.fetchAssets` XPC round-trips through the 4-slot lookup queue.
/// A handle is a snapshot: any change to the library (an edit, a deletion, a new selection) raises the
/// revision, and handles of another revision are never returned.
final class AssetCache<Handle: Sendable>: Sendable {
    private struct State {
        var handles: [String: Handle] = [:]
        var updatedAt: ContinuousClock.Instant = .now
        var revision = Int.min
    }

    private let state = Mutex(State())
    private let maxCount: Int
    private let ttl: Duration

    init(maxCount: Int = 2048, ttl: Duration = .seconds(60)) {
        self.maxCount = maxCount
        self.ttl = ttl
    }

    func get(_ id: String, revision: Int, now: ContinuousClock.Instant = .now) -> Handle? {
        state.withLock { state in
            guard state.revision == revision, now - state.updatedAt < ttl else {
                state.handles.removeAll(keepingCapacity: false)
                return nil
            }
            return state.handles[id]
        }
    }

    func insert(_ batch: [String: Handle], revision: Int, now: ContinuousClock.Instant = .now) {
        guard !batch.isEmpty else { return }
        state.withLock { state in
            if state.revision != revision || now - state.updatedAt >= ttl || state.handles.count + batch.count > maxCount {
                state.handles.removeAll(keepingCapacity: true)
            }
            state.revision = revision
            state.updatedAt = now
            for (id, handle) in batch {
                if state.handles.count >= maxCount { break }
                state.handles[id] = handle
            }
        }
    }

    func clear() {
        state.withLock { $0.handles.removeAll(keepingCapacity: false) }
    }
}
