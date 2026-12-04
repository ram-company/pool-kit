public import CoreGraphics

/// Where thumbnails wait between loads, so a grid shows a photo without asking its source again.
///
/// A store only keeps and gives back. It never loads from a source, and it does not know who may see
/// a picture: whoever reads it checks what the person shares first, and tells it what to forget.
public protocol ThumbnailStore: Sendable {
    /// The thumbnail held in memory for exactly this key, or nil. It never reads a file, so a grid
    /// may ask on the main thread while it scrolls.
    func cached(_ key: ThumbnailKey) -> CGImage?

    /// The thumbnail for exactly this key, from memory or from where the store keeps them.
    func thumbnail(for key: ThumbnailKey) async -> CGImage?

    /// Keeps `image` under `key` and returns at once. A store that writes does so later, and may
    /// drop the picture when it is full or busy: it is then loaded again another time.
    func insert(_ image: CGImage, for key: ThumbnailKey)

    /// Forgets every thumbnail of `source` but those of the photos in `ids`, in memory before it
    /// returns: what the person stopped sharing, or deleted, is never given back.
    func keepOnly(_ ids: Set<String>, source: String) async

    /// Forgets every thumbnail of `source`, or of every source for nil.
    func removeAll(source: String?) async

    /// How much the store may hold in memory from now on. It only frees.
    func apply(_ policy: ImageMemoryPolicy)

    /// The photo's average colour as of its current version, for a tile to show while its picture loads;
    /// nil when the store has none. Read from memory, so a grid may ask on the main thread. The default
    /// has none.
    func averageColor(of photo: PhotoRecord) -> CGColor?

    /// A very small square of the photo, as of its current version, when the store keeps one and can give it
    /// without reading the disk, for a tile to show at any scroll speed. The default keeps none.
    func tinyThumbnail(of photo: PhotoRecord) -> CGImage?
}

extension ThumbnailStore {
    public func averageColor(of photo: PhotoRecord) -> CGColor? { nil }
    public func tinyThumbnail(of photo: PhotoRecord) -> CGImage? { nil }
}

/// Which stored thumbnail: one photo, one version of its pixels, one size and one framing.
public struct ThumbnailKey: Sendable, Hashable {
    /// The `AssetSource.id` the photo came from.
    public var source: String
    /// The photo's id in that source.
    public var photo: String
    /// The version of the pixels it was drawn from, `PhotoRecord.contentSignature`: an edit moves it,
    /// so the old thumbnail is never found for the edited photo.
    public var contentVersion: String
    /// The side in pixels its framing is drawn at.
    public var pixelSide: Int
    public var framing: ThumbnailFraming

    public init(source: String, photo: String, contentVersion: String, pixelSide: Int, framing: ThumbnailFraming = .whole) {
        self.source = source
        self.photo = photo
        self.contentVersion = contentVersion
        self.pixelSide = pixelSide
        self.framing = framing
    }

    public init(_ photo: PhotoRecord, pixelSide: Int, framing: ThumbnailFraming = .whole) {
        self.init(source: photo.source, photo: photo.id, contentVersion: photo.contentSignature, pixelSide: pixelSide, framing: framing)
    }
}

/// What a thumbnail shows of its photo. Each framing has its own entries, so they never mix.
public enum ThumbnailFraming: String, Sendable, Hashable, CaseIterable {
    /// The middle square, as a square grid tile crops it: `side` pixels a side.
    case square
    /// The whole photo, its longer side `side` pixels.
    case whole

    /// The pixels of a thumbnail of a `width` by `height` photo at `side`; never larger than the photo.
    public func pixelSize(width: Int, height: Int, side: Int) -> CGSize {
        guard width > 0, height > 0, side > 0 else { return .zero }
        switch self {
        case .square:
            let side = min(side, width, height)
            return CGSize(width: side, height: side)
        case .whole:
            let scale = min(CGFloat(side) / CGFloat(max(width, height)), 1)
            return CGSize(width: max(1, (CGFloat(width) * scale).rounded()), height: max(1, (CGFloat(height) * scale).rounded()))
        }
    }

    /// The long side to ask a source for, so the thumbnail is drawn from its answer without enlarging:
    /// a square needs the photo's short side to reach the square's.
    public func loadLongSide(width: Int, height: Int, side: Int) -> CGFloat {
        guard width > 0, height > 0, side > 0 else { return 0 }
        let short = CGFloat(min(width, height)), long = CGFloat(max(width, height))
        switch self {
        case .square: return (long * min(CGFloat(side) / short, 1)).rounded(.up)
        case .whole: return min(CGFloat(side), long)
        }
    }
}

/// How much decoded picture memory is kept beyond what is on screen.
public enum ImageMemoryPolicy: Sendable, Hashable {
    /// The full budget, and sources preheat what a grid is about to show.
    case normal
    /// Memory is tight or the app is in the background: a quarter of the budget, and preheating stops.
    case conserving
    /// Nothing is kept in memory.
    case minimal
}
