public import CoreGraphics
public import PoolSources
import Synchronization

/// A source whose person changes which of its photos they share, as Photos with access to selected
/// photos does: `readable()`, listings and images follow `share(_:)`, and `reshare(_:)` also moves
/// `changeRevision`. Like Photos, it has a remote store, and a photo that is not shared now does
/// not load and is not a failure.
public final class SharingSource: AssetSource {
    public let id: String
    public let records: [PhotoRecord]
    public let albumList: [PhotoAlbum]
    /// Images by photo id, returned as they are whatever size is asked for.
    public let images: [String: CGImage]
    /// Thrown by `requireAccess()` and every listing when set, as a library that is read but not indexed.
    public let refusal: SourceError?
    private let shared = Mutex(ReadablePhotos.all)
    private let nextAfterRead = Mutex<ReadablePhotos?>(nil)
    private let nextAfterListing = Mutex<(readable: ReadablePhotos, announced: Bool)?>(nil)
    private let revision = Mutex(0)

    public init(
        id: String = "photos", records: [PhotoRecord], albums: [PhotoAlbum] = [], images: [String: CGImage] = [:],
        refusal: SourceError? = nil,
    ) {
        self.id = id
        self.records = records
        albumList = albums
        self.images = images
        self.refusal = refusal
    }

    public func share(_ readable: ReadablePhotos) { shared.withLock { $0 = readable } }

    /// Shares `readable` once the next `readable()` has answered, as a person editing the selection
    /// while a search runs.
    public func share(afterNextRead readable: ReadablePhotos) { nextAfterRead.withLock { $0 = readable } }

    /// Shares `readable` once the next listing is read, as a person editing the selection while a pass
    /// runs; with `announced`, as `reshare(_:)` does.
    public func share(afterNextListing readable: ReadablePhotos, announced: Bool = false) {
        nextAfterListing.withLock { $0 = (readable, announced) }
    }

    /// Shares `readable` and moves `changeRevision`, as PhotoKit's observer does.
    public func reshare(_ readable: ReadablePhotos) {
        share(readable)
        revision.withLock { $0 += 1 }
    }

    public var changeRevision: Int { revision.withLock { $0 } }

    public var hasRemoteStore: Bool { true }
    public var hasRemoteLane: Bool { true }

    /// The local lane gives the image; a photo not shared now throws, so it stays pending.
    public func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage? {
        guard isShared(asset.id) else { throw LoadTimedOut() }
        return lane == .local ? images[asset.id] : nil
    }

    public func readable() async -> ReadablePhotos {
        let now = shared.withLock { $0 }
        if let next = nextAfterRead.withLock({ next in defer { next = nil }; return next }) { share(next) }
        return now
    }

    public func requireAccess() throws(SourceError) {
        if let refusal { throw refusal }
        if case .withheld(let reason) = shared.withLock({ $0 }) { throw reason }
    }

    /// Whether the person shares this photo now.
    public func isShared(_ id: String) -> Bool {
        switch shared.withLock({ $0 }) {
        case .all: true
        case .only(let ids): ids.contains(id)
        case .withheld: false
        }
    }

    public func assets() async throws(SourceError) -> [PhotoRecord] {
        try requireAccess()
        let listed = records.filter { isShared($0.id) }
        if let next = nextAfterListing.withLock({ next in defer { next = nil }; return next }) {
            if next.announced { reshare(next.readable) } else { share(next.readable) }
        }
        return listed
    }

    public func albums() async throws(SourceError) -> [PhotoAlbum] {
        try requireAccess()
        return albumList
    }

    public func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        guard isShared(asset.id), let image = images[asset.id] else { throw .missing }
        return image
    }
}
