public import Foundation

/// One photo or video's metadata, as its source reports it.
public struct PhotoRecord: Sendable, Hashable, Codable {
    /// Unique across sources: the PhotoKit id, or the file's absolute path.
    public var id: String
    /// The `AssetSource.id` it came from.
    public var source: String
    /// Changes when the pixels change; a new signature re-embeds the photo.
    public var contentSignature: String
    public var creationDate: Date?
    public var modificationDate: Date?
    public var location: Coordinate?
    public var kind: PhotoKind
    public var isScreenshot: Bool
    public var isFavorite: Bool
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// How long a video runs; zero for a photo.
    public var duration: Duration
    public var traits: PhotoTraits = []
    /// The event the photo belongs to (`PhotoQuery.events` filters by it); nil without a date.
    public var event: Int64?
    /// The town or city it was taken in, "Tbilisi, Georgia"; nil without a location or near none.
    public var place: String?
    /// Bundle id of the app that made the photo, once `Indexer.readCreators` has read it.
    public var creator: String?
    /// Its uniform type identifier, "public.heic"; Photos gives it from macOS 26, iOS 26 and visionOS 26.
    public var contentType: String?
    public var caption: String?
    public var keywords: [String] = []
    /// 1 to 5, set in Photos (macOS 27 and later).
    public var rating: Int?
    /// When it joined the library; Photos gives it from macOS 26, iOS 26 and visionOS 26.
    public var addedDate: Date?

    public init(
        id: String,
        source: String,
        contentSignature: String,
        creationDate: Date?,
        modificationDate: Date?,
        location: Coordinate?,
        kind: PhotoKind,
        isScreenshot: Bool,
        isFavorite: Bool,
        pixelWidth: Int,
        pixelHeight: Int,
        duration: Duration,
        traits: PhotoTraits = [],
        creator: String? = nil,
        event: Int64? = nil,
        place: String? = nil,
        contentType: String? = nil,
        caption: String? = nil,
        keywords: [String] = [],
        rating: Int? = nil,
        addedDate: Date? = nil,
    ) {
        self.id = id
        self.source = source
        self.contentSignature = contentSignature
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.location = location
        self.kind = kind
        self.isScreenshot = isScreenshot
        self.isFavorite = isFavorite
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.duration = duration
        self.traits = traits
        self.creator = creator
        self.event = event
        self.place = place
        self.contentType = contentType
        self.caption = caption
        self.keywords = keywords
        self.rating = rating
        self.addedDate = addedDate
    }
}

/// What a photo is, as its source records it.
public enum PhotoKind: String, Sendable, Hashable, Codable, CaseIterable {
    case photo, video, screenshot, live
    case screenRecording = "screen-recording"
}
