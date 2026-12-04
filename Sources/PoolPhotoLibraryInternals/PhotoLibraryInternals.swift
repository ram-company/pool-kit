public import CoreGraphics
public import Foundation
public import Photos
public import PoolSources

/// The small copy Photos keeps of a photo inside its library package.
public enum LibraryCopy: Sendable {
    case image(CGImage)
    /// No copy holds the image asked for: the PhotoKit stages load the photo.
    case notHeld
    /// One kind of copy is being measured on its own and this photo has none: it is not read at all.
    case skipped
}

/// What a Photos source may get from interfaces macOS does not document. Every method reads the
/// library package or Photos' own objects, so call them only with Photos access.
public protocol PhotoLibraryInternals: Sendable {
    /// The image the model is given, from the library package's copies.
    func libraryCopy(for asset: PhotoRecord, side: CGFloat) -> LibraryCopy
    /// Whether the library package's copies can be read (Full Disk Access).
    var readsLibraryFiles: Bool { get }
    /// The app Photos recorded on the original at `url` ("Saved from …").
    func creator(ofOriginalAt url: URL) -> CreatorRead
    /// The smallest copy iCloud keeps of `photo` that is at least `shortSide` on its short side,
    /// or nil when Photos lists none: the photo's own resource is fetched then.
    func smallestServerCopy(of photo: PHAsset, shortSide: CGFloat) -> PHAssetResource?
    /// Whether Photos' own database, which holds the names, can be opened (Full Disk Access).
    var readsPeopleDatabase: Bool { get }
    /// The faces of the people named in Photos and of the owner, from Photos' own database: empty
    /// when it cannot be opened or holds none, nil when it is there but could not be read.
    func namedFaces() -> [NamedFace]?
}
