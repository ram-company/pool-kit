import Foundation
@_spi(PoolCLI) public import PoolSearch
public import PoolSources

/// What an indexer is doing, as its updates report it.
public enum IndexStatus: Sendable, Hashable, Codable {
    case idle
    /// Listing the library: `total` is its photos and `remaining` those not listed yet, as the listing
    /// goes. Nil at the start of every pass, and throughout for a source that cannot count its photos ahead.
    case readingLibrary(IndexProgress?)
    /// Listing more of the library once its photos are listed: its people, its albums, then the faces it names.
    case listingLibrary(LibraryStep)
    /// Saving what the library listed, one step after another: `done` of `total` rows of that step.
    case savingLibrary(LibraryStep, done: Int, total: Int)
    case loadingModel
    case embedding(IndexProgress, photosPerSecond: Double)
    case readingCreators(checked: Int, found: Int)
    case readingText(read: Int, withText: Int)
    case describing(described: Int)
    case readingFaces(read: Int, faces: Int)
    case ready(IndexProgress)
    /// Nothing runs: the power setting paused indexing, for this reason. Search keeps working on what is indexed.
    case paused(IndexPause, IndexProgress)
}

/// A part of the library a pass lists or saves.
public enum LibraryStep: String, Sendable, Hashable, Codable, CaseIterable {
    /// Saved: the photos listed, against the rows the index holds, then the rows of photos gone.
    case photos
    /// Listed: the people the library names.
    case people
    /// Listed, then saved: each album's photos.
    case albums
    /// Listed: the faces the library names.
    case namedFaces
    /// Saved: every dated photo, grouped into events.
    case events
    /// Saved: every located photo without a place, given one.
    case places
}

/// What one indexing pass did.
public struct IndexSummary: Sendable, Hashable, Codable {
    @_spi(PoolCLI) public var sync: [String: SyncSummary]
    public var embedded: Int
    public var failed: Int
    /// Photos whose image could not be loaded this pass: a load that ran out of time, and a local miss from a
    /// source with a remote store in a pass that does not fetch from it, stay pending; one no lane could load
    /// is stored as a failure.
    public var unavailable: Int
    /// Of `unavailable`, the loads that ran out of time.
    public var timedOut: Int
    /// Images that came from the local lane and from the remote (iCloud) lane.
    public var fromLocal: Int
    public var fromRemote: Int
    public var encoders: Int
    /// How long the pass took.
    public var duration: Duration
    /// The embedding part of `duration`, without reading the library and loading the model.
    public var embeddingDuration: Duration
    public var progress: IndexProgress
    /// Sources that did not answer this pass (a folder macOS may be asking the person about): their
    /// photos stay in the index as they were, and none of them was embedded.
    public var notAnswering: [String]
    /// Why the pass stopped before the end, when the power setting paused it, its face reading included; what it embedded
    /// and the faces it read are saved.
    public var paused: IndexPause?

    @_spi(PoolCLI) public init(
        sync: [String: SyncSummary], embedded: Int, failed: Int, unavailable: Int, fromLocal: Int, fromRemote: Int, encoders: Int,
        duration: Duration, embeddingDuration: Duration, progress: IndexProgress, notAnswering: [String] = [], paused: IndexPause? = nil,
        timedOut: Int = 0,
    ) {
        self.sync = sync
        self.embedded = embedded
        self.failed = failed
        self.unavailable = unavailable
        self.timedOut = timedOut
        self.fromLocal = fromLocal
        self.fromRemote = fromRemote
        self.encoders = encoders
        self.duration = duration
        self.embeddingDuration = embeddingDuration
        self.progress = progress
        self.notAnswering = notAnswering
        self.paused = paused
    }

    /// A summary as a pass gives one, for an app's own tests and previews.
    public init(
        embedded: Int = 0, failed: Int = 0, unavailable: Int = 0, timedOut: Int = 0, fromLocal: Int = 0, fromRemote: Int = 0, encoders: Int = 1,
        duration: Duration = .zero, embeddingDuration: Duration = .zero, progress: IndexProgress, notAnswering: [String] = [], paused: IndexPause? = nil,
    ) {
        self.init(
            sync: [:], embedded: embedded, failed: failed, unavailable: unavailable, fromLocal: fromLocal, fromRemote: fromRemote, encoders: encoders,
            duration: duration, embeddingDuration: embeddingDuration, progress: progress, notAnswering: notAnswering, paused: paused, timedOut: timedOut)
    }

    private enum CodingKeys: String, CodingKey {
        case sync, embedded, failed, unavailable, timedOut, fromLocal, fromRemote, encoders, progress, notAnswering, paused
        case duration = "seconds", embeddingDuration = "embeddingSeconds"
    }
}

/// How a pass runs. The defaults are a Mac's: 16 local reads, 48 iCloud fetches and 3 encoders at once. A count set
/// below the least a pass can run with is kept as that least: one local read, one encoder, no iCloud fetch.
public struct IndexOptions: Sendable {
    public var localWorkers = 16 { didSet { localWorkers = max(1, localWorkers) } }
    /// iCloud throughput rises to about 12 fetches/s at 48 to 64 at once and falls past that. 0 fetches nothing from
    /// iCloud: photos only there stay pending.
    public var remoteWorkers = 48 { didSet { remoteWorkers = max(0, remoteWorkers) } }
    /// 1 is the Neural Engine alone, 2 adds the GPU (245 photos/s against 205), 3 the CPU as well.
    public var encoders = 3 { didSet { encoders = max(1, encoders) } }
    public var retryFailures = false
    public var limit: Int?
    /// When `PoolConfig.faces` is set, whether `index()` reads and groups faces after embedding.
    /// Set to `false` to finish indexing first and call `readFaces()` separately.
    public var readsFaces = true
    @_spi(PoolCLI) public var job = IndexJob.stills
    /// Asked before a pass starts, once the library is listed, and before each photo it loads, with the photos
    /// left to embed: a reason stops the pass after the loads and batches in flight, and it returns with
    /// `IndexSummary.paused` set. Nil never pauses.
    @_spi(PoolCLI) public var pause: (@Sendable (_ remaining: Int) -> IndexPause?)?
    /// The photos a pass embeds first, asked before each page it hands to its lanes, so an answer that changes
    /// re-aims a pass under way: those `PhotoQuery`'s filters leave in, newest first, then every other photo, newest
    /// first. The query is settled for the index it is asked of; its texts, order and paging are not used. Nil, or
    /// a nil answer, starts with the newest.
    package var startingWith: (@Sendable () -> PhotoQuery?)?
    /// When set, the pass embeds only the photos this settled query's filters leave in, newest first, and stops there
    /// instead of embedding the rest of the library. Asked once the library is listed (or up front when its filters need
    /// no names from the listing).
    package var scope: (@Sendable () throws(IndexError) -> PhotoQuery)?
    /// The raw query behind `scope`, used to decide whether a first listing can overlap embedding and to read its dates,
    /// kinds and favourites ahead of the rest.
    package var scopeQuery: PhotoQuery?
    /// Loads the model while the library is listed, for a pass the person asked for: a pass with nothing
    /// to embed then loads it for nothing.
    package var loadsModelWhileListing = false
    /// False lists the library and stops there: reading faces needs the photos, not their vectors, so it never loads the model.
    package var embeds = true
    /// How long a pass waits for its sources to count their photos ahead before it lists without a count.
    package var listingCountLimit = Duration.seconds(5)
    /// Called for each photo a pass loads or gives up on and each batch it saves, so a watcher can tell slow work from none.
    package var heard: (@Sendable () -> Void)?

    public init() { }
}

/// Stills embed one image per photo (a video's poster frame included). Video frames sample every
/// video matching a query and embed each frame, so search can find the moment inside a clip.
@frozen @_spi(PoolCLI) public enum IndexJob: Sendable {
    case stills
    case videoFrames(PhotoQuery)

    /// Whether it embeds the stills.
    public var isStills: Bool {
        if case .stills = self { true } else { false }
    }
}

/// What reading creators did.
@_spi(PoolCLI) public struct CreatorSummary: Sendable, Hashable, Codable {
    public var checked: Int
    public var found: Int
    /// Originals that could not be read this time; the next run tries them again.
    public var unreadable: Int
    public var duration: Duration

    public init(checked: Int, found: Int, unreadable: Int, duration: Duration) {
        self.checked = checked
        self.found = found
        self.unreadable = unreadable
        self.duration = duration
    }

    private enum CodingKeys: String, CodingKey {
        case checked, found, unreadable
        case duration = "seconds"
    }
}

/// What reading text did.
public struct TextSummary: Sendable, Hashable, Codable {
    public var read: Int
    public var withText: Int
    /// Photos whose image could not be loaded; the next run tries them again.
    public var unreadable: Int
    public var duration: Duration
    /// Why the power setting stopped the job before every photo was read, or nil; the next job reads the rest.
    public var paused: IndexPause?

    public init(read: Int, withText: Int, unreadable: Int, duration: Duration) {
        self.init(read: read, withText: withText, unreadable: unreadable, duration: duration, paused: nil)
    }

    public init(read: Int, withText: Int, unreadable: Int, duration: Duration, paused: IndexPause?) {
        self.read = read
        self.withText = withText
        self.unreadable = unreadable
        self.duration = duration
        self.paused = paused
    }

    private enum CodingKeys: String, CodingKey {
        case read, withText, unreadable, paused
        case duration = "seconds"
    }

    /// The same job over another source, added up.
    public static func + (one: TextSummary, other: TextSummary) -> TextSummary {
        TextSummary(
            read: one.read + other.read, withText: one.withText + other.withText,
            unreadable: one.unreadable + other.unreadable, duration: one.duration + other.duration, paused: one.paused ?? other.paused)
    }
}

/// How far analysing video frames has got.
@_spi(PoolCLI) public struct FrameProgress: Sendable, Hashable, Codable {
    public var videos: Int
    public var indexed: Int
    public var unreadable: Int
    public var frames: Int

    public init(videos: Int, indexed: Int, unreadable: Int, frames: Int) {
        self.videos = videos
        self.indexed = indexed
        self.unreadable = unreadable
        self.frames = frames
    }
}

/// How far reading text has got.
@_spi(PoolCLI) public struct TextProgress: Sendable, Hashable, Codable {
    public var read: Int
    public var withText: Int

    public init(read: Int, withText: Int) {
        self.read = read
        self.withText = withText
    }
}

/// How far reading creators has got.
@_spi(PoolCLI) public struct CreatorProgress: Sendable, Hashable, Codable {
    /// Photos whose creator was looked for: found, or not recorded on the original.
    public var read: Int
    public var found: Int

    public init(read: Int, found: Int) {
        self.read = read
        self.found = found
    }
}

/// How far reading faces and grouping them has got.
@_spi(PoolCLI) public struct FaceProgress: Sendable, Hashable, Codable {
    /// Photos a face pass has read.
    public var photosRead: Int
    public var faces: Int
    public var grouped: Int
    public var groups: Int

    public init(photosRead: Int, faces: Int, grouped: Int, groups: Int) {
        self.photosRead = photosRead
        self.faces = faces
        self.grouped = grouped
        self.groups = groups
    }
}

/// One album the index holds, with how many of its photos it holds.
@_spi(PoolCLI) public struct AlbumSummary: Sendable, Hashable, Codable {
    public var source: String
    public var id: String
    public var title: String
    public var kind: PhotoAlbum.Kind
    public var count: Int

    enum CodingKeys: String, CodingKey { case source, id, title, kind, count = "photos" }

    public init(source: String, id: String, title: String, kind: PhotoAlbum.Kind, count: Int) {
        self.source = source
        self.id = id
        self.title = title
        self.kind = kind
        self.count = count
    }
}

/// What the index holds about a search result that helps judge it, read without the people code.
@_spi(PoolCLI) public struct PhotoEvidence: Sendable, Hashable, Codable {
    /// The auto album it is in, when the classifier is sure.
    public var category: String?
    /// Whether text was read in it; nil until the text job has looked at it.
    public var hasText: Bool?
    /// A short piece of its read text around the words asked about.
    public var textMatch: String?

    public init(category: String? = nil, hasText: Bool? = nil, textMatch: String? = nil) {
        self.category = category
        self.hasText = hasText
        self.textMatch = textMatch
    }
}

/// What else the index holds about a photo.
@_spi(PoolCLI) public struct Membership: Sendable, Hashable, Codable {
    public var albums: [String] = []
    public var people: [PersonRef] = []
    public var category: String?
    public var hasText = false
    public var described = false

    public init() { }
}
