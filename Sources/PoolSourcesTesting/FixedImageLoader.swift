public import CoreGraphics
public import Foundation
public import PoolSources
import Synchronization

/// A loader whose pictures, bytes and video files are handed in by photo id, returned as they are
/// whatever is asked, for tests. It records every call in order.
public final class FixedImageLoader: ImageLoading {
    public enum Call: Sendable, Hashable {
        case image(String, ImageRequest)
        case data(String, ImageDataRequest)
        case videoFile(String, allowsNetwork: Bool)
        case startPreheating([String], ImageRequest)
        case stopPreheating([String], ImageRequest)
        case stopAllPreheating
    }

    private let images: [String: CGImage]
    private let data: [String: Data]
    private let videoFiles: [String: URL]
    /// Thrown by every load when set.
    private let failure: ImageFailure?
    private let recorded = Mutex([Call]())

    public init(images: [String: CGImage] = [:], data: [String: Data] = [:], videoFiles: [String: URL] = [:], failure: ImageFailure? = nil) {
        self.images = images
        self.data = data
        self.videoFiles = videoFiles
        self.failure = failure
    }

    public var calls: [Call] { recorded.withLock { $0 } }

    public func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage {
        try answer(.image(photo.id, request), images[photo.id])
    }

    public func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data {
        try answer(.data(photo.id, request), data[photo.id])
    }

    public func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL {
        try answer(.videoFile(photo.id, allowsNetwork: allowsNetwork), videoFiles[photo.id])
    }

    public func startPreheating(_ photos: [PhotoRecord], request: ImageRequest) {
        recorded.withLock { $0.append(.startPreheating(photos.map(\.id), request)) }
    }

    public func stopPreheating(_ photos: [PhotoRecord], request: ImageRequest) {
        recorded.withLock { $0.append(.stopPreheating(photos.map(\.id), request)) }
    }

    public func stopPreheating() {
        recorded.withLock { $0.append(.stopAllPreheating) }
    }

    private func answer<Value>(_ call: Call, _ value: Value?) throws(ImageFailure) -> Value {
        recorded.withLock { $0.append(call) }
        if let failure { throw failure }
        guard let value else { throw .missing }
        return value
    }
}
