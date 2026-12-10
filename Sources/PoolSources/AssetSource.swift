public import CoreGraphics
public import Foundation

/// Where photos come from; index, search, sheets and exports are the same for every source.
///
/// A new source states its `id`, `requireAccess()`, `assets()` and `image(for:longSide:)`; the rest
/// has defaults for a source that is all on this Mac, with no albums, people or videos to sample,
/// and that is only read.
/// `AssetSources.source(id:photoLibrary:)` in PoolKit turns a stored id back into the source, so add it there too.
public protocol AssetSource: Sendable {
    /// Stable and unique across sources; stored with every photo: `photos`, `folder:/Users/me/Areas`.
    var id: String { get }

    /// Throws unless the source can be read now. Never prompts.
    func requireAccess() throws(SourceError)

    /// Which of its photos the person lets this app read now. Search shows, and the index keeps, only
    /// those. Never prompts; the default, for a source that is all readable, is `.all`.
    func readable() async -> ReadablePhotos

    /// A number that moves when the source changes, the person's selection included, counted from its
    /// first read. A pass reads it before it lists the source and runs again when it moved. The
    /// default never moves.
    var changeRevision: Int { get }

    func assets() async throws(SourceError) -> [PhotoRecord]

    /// The same listing, reusing what the index already holds for photos that have not changed.
    /// Photos answers captions and keywords with a lookup per photo, which took most of a
    /// 49,000-photo sync; the default reads everything again.
    func assets(reusing stored: [String: StoredDetails]) async throws(SourceError) -> [PhotoRecord]

    /// Whether this listing reads the details a later one may reuse (caption, keywords, rating).
    var readsDetails: Bool { get }

    /// Where the source's history of its changes stands now, to ask from later; nil for a source that
    /// keeps none. A pass reads it before a whole listing and saves the two together, so a change
    /// between them is told again, never missed.
    func changePosition() async -> Data?

    /// What changed since `position`. Nil when the source cannot say (it keeps no history, its
    /// history no longer reaches back that far, or the person shares a selection): the pass then
    /// lists everything.
    func changes(since position: Data) async throws(SourceError) -> SourceChanges?

    /// Albums as the source organises them: Photos' albums, shared albums and a few smart
    /// albums no other filter covers; a folder's subfolders.
    func albums() async throws(SourceError) -> [PhotoAlbum]

    /// People the source recognises in photos, as albums of kind `person` or `me`. Nil when they
    /// could not be read this time: the index then keeps the people it has.
    func people() async throws(SourceError) -> [PhotoAlbum]?

    /// Faces the source already knows by name, each with where it is in its photo (people named in
    /// Photos). Nil when they could not be read this time: the index then keeps the ones it has.
    func namedFaces() async throws(SourceError) -> [NamedFace]?

    /// Whether photos can live in a remote store (iCloud) and not on this Mac. Where they cannot,
    /// a photo the local lane fails to load is unreadable, not merely elsewhere.
    var hasRemoteStore: Bool { get }

    /// Whether this pass fetches from that store, in the indexing pipeline's own lane.
    var hasRemoteLane: Bool { get }

    /// The image the model sees: `side` on the short side, the long side at most three times that.
    /// The local lane must be fast and never touch the network; the remote lane may.
    /// Nil when the lane cannot load it; throws when the fetch ran out of time, which a later pass may not.
    func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage?

    /// Sampled frames of a video for the model; empty when the lane cannot read it.
    func videoFrames(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> [VideoFrame]

    /// The app that made the photo, as recorded on its original. With `network` false, only
    /// originals on this Mac are read.
    func creator(for id: String, network: Bool) async -> CreatorRead

    /// The frame of a video at `time`, for people to look at.
    func videoFrame(for asset: PhotoRecord, at time: Duration, longSide: CGFloat) async -> CGImage?

    /// An image for people to look at, at most `longSide` on the long side; throws why there is none.
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage

    /// The bytes each of `assets` takes in the source, by id: what deleting it frees. A photo the source
    /// cannot say for now is left out; the default says nothing.
    func byteSizes(of assets: [PhotoRecord]) async -> [String: Int]

    /// The same image only when this Mac has it: nothing is fetched and the answer is quick. Nil
    /// when it would have to come from elsewhere.
    func localImage(for asset: PhotoRecord, longSide: CGFloat) async -> CGImage?

    /// The same image from what this Mac holds, never fetched; throws why there is none, `notOnDevice`
    /// for a photo only in the remote store.
    func onDeviceImage(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage

    /// The image an opt-in job reads, `side` on the short side (`AssetSources.jobTargetSize`): the
    /// copy on this Mac, else the remote one where this pass fetches it and `network` allows. Nil when
    /// only a smaller stand-in can be had.
    func jobImage(for asset: PhotoRecord, side: CGFloat, network: Bool) async -> CGImage?

    /// Gets ready the pictures `localImage(for:longSide:)` will be asked for, as a grid does for the
    /// rows about to scroll in. Returns at once; the default prepares nothing.
    func startPreheating(_ photos: [PhotoRecord], longSide: CGFloat)

    /// Lets go of what `startPreheating` prepared for these photos at this size.
    func stopPreheating(_ photos: [PhotoRecord], longSide: CGFloat)

    /// Lets go of everything prepared, as when memory runs short.
    func stopPreheating()

    /// The kinds of change this source makes; none for a source that is only read.
    var changeKinds: Set<LibraryChange.Kind> { get }

    /// The albums a change may be made to, as the source holds them now: id and title, without
    /// their photos, so a host can check a title it settled earlier before it changes anything.
    func changeableAlbums() async throws(SourceError) -> [ChangeOutcome.Album]

    /// Makes one change and says what it did to each photo, with the change that takes it back.
    /// A source makes it whole or not at all where its store allows (Photos does); what it could not
    /// change is in `refused`. It may wait on the system asking the person, as Photos does for a delete.
    func apply(_ change: LibraryChange) async throws(ChangeFailure) -> ChangeOutcome
}

/// What reading a source can fail with: access the person has not given, something that cannot be
/// read, something that does not answer, or a stored source id no source answers to.
public enum SourceError: Error, Sendable, Hashable {
    case access(AccessFailure)
    /// What could not be read, and why, as a sentence.
    case unreadable(String)
    /// The folder at this path did not open in time: most likely macOS is asking the person at the
    /// Mac whether it may be read. An indexing pass leaves that source's photos as they are.
    case notAnswering(path: String)
    case unknownSource(String)

    public enum AccessFailure: Sendable, Hashable {
        case notDetermined
        case denied
        case restricted
        case limited
    }
}

/// Which of a source's photos the person lets this app read now.
public enum ReadablePhotos: Sendable, Hashable {
    /// Every photo the source lists.
    case all
    /// Only these ids: the photos the person selected. An empty set is an empty selection.
    case only(Set<String>)
    /// None can be read, or the source cannot tell which now: its photos are withheld from search
    /// and kept in the index until it can.
    case withheld(SourceError)
}

/// Why a source could not give a photo's image.
public enum ImageFailure: Error, Sendable, Hashable {
    /// The source no longer has the photo.
    case missing
    /// It is only in the source's remote store, and this request did not or could not fetch it.
    case notOnDevice
    case timedOut
    case cancelled
    /// The source's own reason, as a sentence.
    case unreadable(String)
    /// The file at this path did not open in time, as `SourceError.notAnswering` for a folder.
    case notAnswering(path: String)
}

/// A fetch that ran out of time: the photo may load on a later pass, so it is not a failure to store.
public struct LoadTimedOut: Error, Sendable {
    public init() { }
}

public enum FetchLane: Sendable {
    case local, remote
}

public struct PhotoAlbum: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case album, shared, smart, folder, person, me

        public var isPerson: Bool { self == .person || self == .me }
    }

    /// Stable within its source: a PhotoKit collection identifier, or a folder path.
    public var id: String
    public var title: String
    public var kind: Kind
    public var photoIDs: [String]

    public init(id: String, title: String, kind: Kind, photoIDs: [String]) {
        self.id = id
        self.title = title
        self.kind = kind
        self.photoIDs = photoIDs
    }
}

/// What reading a photo's original said about the app that made it.
@frozen public enum CreatorRead: Sendable, Hashable {
    case app(String)
    /// The original was read and records no app: final.
    case none
    /// The original could not be read now (a download timed out): tried again next run.
    case unreadable
}

@_spi(PoolCLI) public enum AssetSources: Sendable {
    /// What every folder source's id starts with, before the folder's absolute path.
    public static let folderIDPrefix = "folder:"

    /// The model's target size for an image of this shape, the way the Pool app's indexing does it.
    /// The size an opt-in job reads a photo at: `side` on the short side, never enlarged, and at most
    /// 16 megapixels, so a long page capture keeps a readable width without filling memory.
    public static func jobTargetSize(width: Int, height: Int, side: CGFloat) -> CGSize {
        guard side > 0, width > 0, height > 0 else { return .zero }
        let width = CGFloat(width), height = CGFloat(height)
        let scale = min(side / min(width, height), (16_000_000 / (width * height)).squareRoot(), 1)
        return CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
    }

    /// Whether `image` is what a job asked for and not a smaller stand-in.
    public static func isJobSized(_ image: CGImage, width: Int, height: Int, side: CGFloat) -> Bool {
        let size = jobTargetSize(width: width, height: height, side: side)
        return CGFloat(min(image.width, image.height)) >= min(size.width, size.height) * 0.9
    }

    public static func indexingTargetSize(width: Int, height: Int, side: CGFloat) -> CGSize {
        guard side > 0, width > 0, height > 0 else { return .zero }
        let width = CGFloat(width), height = CGFloat(height)
        let short = min(width, height), long = max(width, height)
        let longSide = min(side * (long / short), side * 3)
        let scale = min(longSide / long, 1)
        return CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
    }
}

/// What the index holds of the details that are slow to read from a source.
public struct StoredDetails: Sendable {
    public var modificationDate: Date?
    public var caption: String?
    public var keywords: [String]
    public var rating: Int?

    public init(modificationDate: Date?, caption: String?, keywords: [String], rating: Int?) {
        self.modificationDate = modificationDate
        self.caption = caption
        self.keywords = keywords
        self.rating = rating
    }
}

extension AssetSource {
    public func assets(reusing stored: [String: StoredDetails]) async throws(SourceError) -> [PhotoRecord] {
        try await assets()
    }

    public func readable() async -> ReadablePhotos { .all }
    public func changePosition() async -> Data? { nil }
    public func changes(since position: Data) async throws(SourceError) -> SourceChanges? { nil }
    public var changeRevision: Int { 0 }
    public func byteSizes(of assets: [PhotoRecord]) async -> [String: Int] { [:] }
    public func albums() async throws(SourceError) -> [PhotoAlbum] { [] }
    public func people() async throws(SourceError) -> [PhotoAlbum]? { [] }
    public func namedFaces() async throws(SourceError) -> [NamedFace]? { [] }
    public var readsDetails: Bool { false }
    public var hasRemoteStore: Bool { false }
    public var hasRemoteLane: Bool { false }
    public var changeKinds: Set<LibraryChange.Kind> { [] }
    public func changeableAlbums() async throws(SourceError) -> [ChangeOutcome.Album] { [] }

    public func apply(_ change: LibraryChange) async throws(ChangeFailure) -> ChangeOutcome {
        throw .unsupported(change.kind)
    }

    /// The viewing image at the model's size, from the local lane only.
    public func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async -> CGImage? {
        guard lane == .local else { return nil }
        let size = AssetSources.indexingTargetSize(width: asset.pixelWidth, height: asset.pixelHeight, side: side)
        guard size.width > 0 else { return nil }
        return try? await image(for: asset, longSide: max(size.width, size.height))
    }

    /// A source that is all on this Mac has nothing else to give.
    public func localImage(for asset: PhotoRecord, longSide: CGFloat) async -> CGImage? {
        try? await image(for: asset, longSide: longSide)
    }

    public func onDeviceImage(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        try await image(for: asset, longSide: longSide)
    }

    /// `jobImage(for:side:network:)`, from the remote store too where this pass fetches from it.
    public func jobImage(for asset: PhotoRecord, side: CGFloat) async -> CGImage? {
        await jobImage(for: asset, side: side, network: true)
    }

    public func jobImage(for asset: PhotoRecord, side: CGFloat, network: Bool) async -> CGImage? {
        let size = AssetSources.jobTargetSize(width: asset.pixelWidth, height: asset.pixelHeight, side: side)
        guard size.width > 0 else { return nil }
        return try? await image(for: asset, longSide: max(size.width, size.height))
    }

    public func startPreheating(_ photos: [PhotoRecord], longSide: CGFloat) { }
    public func stopPreheating(_ photos: [PhotoRecord], longSide: CGFloat) { }
    public func stopPreheating() { }

    public func videoFrames(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async -> [VideoFrame] { [] }
    public func creator(for id: String, network: Bool) async -> CreatorRead { .none }
    public func videoFrame(for asset: PhotoRecord, at time: Duration, longSide: CGFloat) async -> CGImage? { nil }
}
