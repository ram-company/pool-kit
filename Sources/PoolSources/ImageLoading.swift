public import CoreGraphics
public import Foundation

/// What a source asks of whatever loads its photos: a picture, the encoded bytes behind one, and a
/// video's file. The Photos source reads through one, so an app hands it its own image manager and
/// indexing, text reading and thumbnails all load through that.
///
/// A load runs off the caller's actor and sets no time limit: the source that calls it does. Cancelling
/// the task cancels the load, which then throws `.cancelled`.
public protocol ImageLoading: Sendable {
    /// One picture of the photo, upright, fitted inside `request.size` with its shape kept.
    func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage

    /// The encoded bytes of one copy of the photo, as its store keeps them. An image manager has no call
    /// for these, which is why a loader answers for both.
    func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data

    /// A file the video's frames are read from; with `allowsNetwork`, the smallest rendition its store
    /// fetches. Throws `.unreadable` for a video that has no single file.
    func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL

    /// Gets pictures ready before they are asked for, as a grid does for the rows about to scroll in:
    /// the same request then answers sooner. Returns at once. The default prepares nothing.
    func startPreheating(_ photos: [PhotoRecord], request: ImageRequest)

    /// Lets go of what `startPreheating` prepared for these photos at this request.
    func stopPreheating(_ photos: [PhotoRecord], request: ImageRequest)

    /// Lets go of everything prepared, as when memory runs short.
    func stopPreheating()
}

extension ImageLoading {
    public func startPreheating(_ photos: [PhotoRecord], request: ImageRequest) { }
    public func stopPreheating(_ photos: [PhotoRecord], request: ImageRequest) { }
    public func stopPreheating() { }
}

/// One picture asked of an `ImageLoading`.
public struct ImageRequest: Sendable, Hashable {
    public enum Delivery: Sendable, Hashable {
        /// The picture at the asked size, however long that takes.
        case sharp
        /// Whatever copy is ready on this device, at once: it may be smaller than asked. A loader
        /// that has none ready throws `.notOnDevice`.
        case quick
    }

    /// The pixels the picture fits inside.
    public var size: CGSize
    public var delivery: Delivery
    /// Whether a sharp picture comes at exactly the fitted size. Without it a loader may answer a
    /// little larger, sooner.
    public var resizesExactly: Bool
    /// Whether a photo that is not on this device may be fetched from its remote store.
    public var allowsNetwork: Bool

    public init(size: CGSize, delivery: Delivery = .sharp, resizesExactly: Bool = true, allowsNetwork: Bool = false) {
        self.size = size
        self.delivery = delivery
        self.resizesExactly = resizesExactly
        self.allowsNetwork = allowsNetwork
    }
}

/// The encoded bytes asked of an `ImageLoading`.
public struct ImageDataRequest: Sendable, Hashable {
    public enum Copy: Sendable, Hashable {
        /// The photo as it looks now, edits applied, at full size.
        case current
        /// The smallest copy the store keeps that is at least `shortSide` pixels on its short side.
        /// A loader that cannot tell its copies apart answers as for `.current`.
        case smallest(shortSide: CGFloat)
    }

    public var copy: Copy
    /// Whether a copy that is not on this device may be fetched from its remote store.
    public var allowsNetwork: Bool

    public init(copy: Copy = .current, allowsNetwork: Bool = false) {
        self.copy = copy
        self.allowsNetwork = allowsNetwork
    }
}
