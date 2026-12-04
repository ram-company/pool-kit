public import CoreGraphics
public import PoolSources

/// A source whose photos, albums and images are handed in, for tests and previews.
public struct InMemoryAssetSource: AssetSource {
    public let id: String
    public var records: [PhotoRecord]
    public var albumList: [PhotoAlbum]
    /// Images by photo id, returned as they are whatever size is asked for.
    public var images: [String: CGImage]
    /// Thrown by every read that can throw when set; images then read as missing, as a source without access would.
    public var failure: SourceError?

    public init(
        id: String = "memory",
        records: [PhotoRecord] = [],
        albums: [PhotoAlbum] = [],
        images: [String: CGImage] = [:],
        failure: SourceError? = nil,
    ) {
        self.id = id
        self.records = records
        albumList = albums
        self.images = images
        self.failure = failure
    }

    public func requireAccess() throws(SourceError) {
        if let failure { throw failure }
    }

    public func assets() async throws(SourceError) -> [PhotoRecord] {
        try requireAccess()
        return records
    }

    public func albums() async throws(SourceError) -> [PhotoAlbum] {
        try requireAccess()
        return albumList
    }

    public func people() async throws(SourceError) -> [PhotoAlbum]? {
        try requireAccess()
        return []
    }

    public func namedFaces() async throws(SourceError) -> [NamedFace]? {
        try requireAccess()
        return []
    }

    public func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        guard failure == nil, let image = images[asset.id] else { throw .missing }
        return image
    }
}
