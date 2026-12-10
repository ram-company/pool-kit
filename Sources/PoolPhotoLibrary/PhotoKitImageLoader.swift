#if os(macOS)
internal import AppKit
#else
internal import UIKit
#endif
internal import AVFoundation
public import CoreGraphics
public import Foundation
public import Photos
import PoolPhotoLibraryInternals
public import PoolSources
import Synchronization

/// `ImageLoading` on PhotoKit, through any image manager. Pass an app's own `PHCachingImageManager` and
/// the pictures it prepares for a grid also serve indexing and thumbnails; preheating then prepares
/// through it too. A plain manager prepares nothing.
/// A loader that knows a photo as Photos has it now, which an edit since the listing may have turned or cropped.
protocol CurrentPhotos: Sendable {
    func current(_ photo: PhotoRecord) async -> PhotoRecord
}

public struct PhotoKitImageLoader: ImageLoading, CurrentPhotos {
    public let manager: PHImageManager
    /// What the source has of undocumented interfaces, for the smallest copy iCloud keeps.
    let internals: (any PhotoLibraryInternals)?

    public init(manager: PHImageManager = .default()) {
        self.init(manager: manager, internals: nil)
    }

    init(manager: PHImageManager, internals: (any PhotoLibraryInternals)?) {
        self.manager = manager
        self.internals = internals
    }

    /// The same loader, finding iCloud's smaller copies through `internals`.
    func reading(with internals: (any PhotoLibraryInternals)?) -> Self {
        Self(manager: manager, internals: internals)
    }

    /// `photo` at the size Photos gives it now: an edit since the last listing may have turned or cropped it.
    func current(_ photo: PhotoRecord) async -> PhotoRecord {
        guard let asset = await PhotoLibrarySource.fetched(photo.id) else { return photo }
        return Self.sized(photo, by: asset)
    }

    static func sized(_ photo: PhotoRecord, by asset: PHAsset) -> PhotoRecord {
        var photo = photo
        photo.pixelWidth = asset.pixelWidth
        photo.pixelHeight = asset.pixelHeight
        return photo
    }

    public func image(for photo: PhotoRecord, request: ImageRequest) async throws(ImageFailure) -> CGImage {
        guard let asset = await PhotoLibrarySource.fetched(photo.id) else { throw .missing }
        return try await image(for: asset, request: request)
    }

    func image(for asset: PHAsset, request: ImageRequest) async throws(ImageFailure) -> CGImage {
        let quick = request.delivery == .quick
        let options = Self.options(for: request)
        let manager = manager
        let answer: Result<CGImage, ImageFailure>? = try? await PhotoLibrarySource.answer(timeout: nil) { finish in
            manager.requestImage(for: asset, targetSize: request.size, contentMode: .aspectFit, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true {
                    // Opportunistic delivery follows a degraded image with the real one. Fast delivery
                    // answers once, so a degraded image there means there is no better one on this device.
                    if quick { finish(.failure(.notOnDevice)) }
                    return
                }
                finish(Self.cgImage(of: image).map(Result.success) ?? .failure(Self.failure(from: info, network: request.allowsNetwork)))
            }
        } cancel: { id in
            manager.cancelImageRequest(id)
        }
        guard let answer else { throw .cancelled }
        return try answer.get()
    }

    /// `.current` is the image manager's data of the photo as it looks now; `.smallest` the smallest copy
    /// iCloud keeps that is large enough, when the source can tell, else the photo's own resource.
    public func data(for photo: PhotoRecord, request: ImageDataRequest) async throws(ImageFailure) -> Data {
        switch request.copy {
        case .current: try await imageData(for: photo, allowsNetwork: request.allowsNetwork)
        case .smallest(let shortSide): try await resourceData(for: photo, shortSide: shortSide, allowsNetwork: request.allowsNetwork)
        }
    }

    /// The image manager's encoded data of the photo: `requestImageDataAndOrientation`, edits applied.
    func imageData(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> Data {
        guard let asset = await PhotoLibrarySource.fetched(photo.id) else { throw .missing }
        return try await imageData(for: asset, allowsNetwork: allowsNetwork)
    }

    func imageData(for asset: PHAsset, allowsNetwork: Bool) async throws(ImageFailure) -> Data {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = allowsNetwork
        options.version = .current
        let manager = manager
        let answer: Result<Data, ImageFailure>? = try? await PhotoLibrarySource.answer(timeout: nil) { finish in
            manager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                finish(data.map(Result.success) ?? .failure(Self.failure(from: info, network: allowsNetwork)))
            }
        } cancel: { id in
            manager.cancelImageRequest(id)
        }
        guard let answer else { throw .cancelled }
        return try answer.get()
    }

    /// A resource's bytes through `PHAssetResourceManager`: the photo's own, or with `shortSide` the
    /// smallest copy iCloud keeps that is at least that large.
    func resourceData(for photo: PhotoRecord, shortSide: CGFloat?, allowsNetwork: Bool) async throws(ImageFailure) -> Data {
        guard let asset = await PhotoLibrarySource.fetched(photo.id) else { throw .missing }
        return try await resourceData(for: asset, shortSide: shortSide, allowsNetwork: allowsNetwork)
    }

    func resourceData(for asset: PHAsset, shortSide: CGFloat?, allowsNetwork: Bool) async throws(ImageFailure) -> Data {
        let own = PHAssetResource.assetResources(for: asset)
        let original = own.first { $0.type == .fullSizePhoto } ?? own.first { $0.type == .photo }
        guard let resource = shortSide.flatMap({ internals?.smallestServerCopy(of: asset, shortSide: $0) }) ?? original else {
            throw .unreadable("Photos lists no picture resource for it.")
        }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowsNetwork
        let manager = PHAssetResourceManager.default()
        let received = Received()
        let answer: Result<Data, ImageFailure>? = try? await PhotoLibrarySource.answer(timeout: nil) { finish in
            manager.requestData(for: resource, options: options) { chunk in
                received.data.withLock { $0.append(chunk) }
            } completionHandler: { error in
                finish(error.map { .failure(Self.failure(from: [PHImageErrorKey: $0], network: allowsNetwork)) } ?? .success(received.data.withLock { $0 }))
            }
        } cancel: { id in
            manager.cancelDataRequest(id)
        }
        guard let answer else { throw .cancelled }
        return try answer.get()
    }

    /// On the device, the file Photos keeps; with `allowsNetwork`, the lowest-quality rendition from iCloud,
    /// which is plenty for frames at a model's size and far smaller than the original.
    public func videoFile(for photo: PhotoRecord, allowsNetwork: Bool) async throws(ImageFailure) -> URL {
        guard let video = await PhotoLibrarySource.fetched(photo.id) else { throw .missing }
        return try await videoFile(for: video, allowsNetwork: allowsNetwork)
    }

    func videoFile(for video: PHAsset, allowsNetwork: Bool) async throws(ImageFailure) -> URL {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = allowsNetwork
        options.deliveryMode = allowsNetwork ? .fastFormat : .automatic
        options.version = .current
        let manager = manager
        // AVAsset is not Sendable; a URL is. Slow-motion clips come back as compositions without one.
        let answer: Result<URL, ImageFailure>? = try? await PhotoLibrarySource.answer(timeout: nil) { finish in
            manager.requestAVAsset(forVideo: video, options: options) { asset, _, info in
                if let url = (asset as? AVURLAsset)?.url { return finish(.success(url)) }
                finish(.failure(asset == nil ? Self.failure(from: info, network: allowsNetwork) : .unreadable("Photos gives this video as a composition, with no single file.")))
            }
        } cancel: { id in
            manager.cancelImageRequest(id)
        }
        guard let answer else { throw .cancelled }
        return try answer.get()
    }

    public func startPreheating(_ photos: [PhotoRecord], request: ImageRequest) {
        guard let caching = manager as? PHCachingImageManager, let assets = Self.assets(photos) else { return }
        caching.startCachingImages(for: assets, targetSize: request.size, contentMode: .aspectFit, options: Self.options(for: request))
    }

    public func stopPreheating(_ photos: [PhotoRecord], request: ImageRequest) {
        guard let caching = manager as? PHCachingImageManager, let assets = Self.assets(photos) else { return }
        caching.stopCachingImages(for: assets, targetSize: request.size, contentMode: .aspectFit, options: Self.options(for: request))
    }

    public func stopPreheating() {
        (manager as? PHCachingImageManager)?.stopCachingImagesForAllAssets()
    }

    private static func assets(_ photos: [PhotoRecord]) -> [PHAsset]? {
        guard !photos.isEmpty else { return nil }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: photos.map(\.id), options: nil)
        var assets = [PHAsset]()
        assets.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }

    /// One request's options; preheating passes the same ones, since PhotoKit answers sooner only for those.
    static func options(for request: ImageRequest) -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        switch request.delivery {
        case .sharp:
            options.deliveryMode = .highQualityFormat
            options.resizeMode = request.resizesExactly ? .exact : .fast
        case .quick:
            options.deliveryMode = .fastFormat
            options.resizeMode = .fast
        }
        options.isNetworkAccessAllowed = request.allowsNetwork
        options.isSynchronous = false
        options.version = .current
        return options
    }

    private final class Received: Sendable {
        let data = Mutex(Data())
    }

    /// What a result handler's `info` says when it came without an image; one iCloud could not send is not on the device.
    static func failure(from info: [AnyHashable: Any]?, network: Bool) -> ImageFailure {
        if (info?[PHImageCancelledKey] as? Bool) == true { return .cancelled }
        let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) == true
        let error = info?[PHImageErrorKey] as? NSError
        if let error, isNetworkFailure(error) { return .notOnDevice }
        if inCloud, !network || error == nil { return .notOnDevice }
        let fetching = inCloud ? " while fetching it from iCloud" : ""
        guard let error else { return .unreadable("Photos gave no image and no reason\(fetching).") }
        return .unreadable("Photos failed\(fetching): \(error.localizedDescription) (\(error.domain) \(error.code))")
    }

    /// Photos' network codes, or any URL loading error in the chain of underlying errors.
    private static func isNetworkFailure(_ error: NSError) -> Bool {
        var next: NSError? = error
        while let error = next {
            if error.domain == NSURLErrorDomain { return true }
            if error.domain == PHPhotosError.errorDomain,
               [PHPhotosError.Code.networkError, .networkAccessRequired].contains(where: { $0.rawValue == error.code }) {
                return true
            }
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    #if os(macOS)
    static func cgImage(of image: NSImage?) -> CGImage? {
        image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    #else
    static func cgImage(of image: UIImage?) -> CGImage? {
        guard let image, image.imageOrientation != .up else { return image?.cgImage }
        // `cgImage` ignores the orientation, so a turned image is drawn upright first.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }
    #endif
}

extension ImageLoading where Self == PhotoKitImageLoader {
    /// PhotoKit through `manager`: pass an app's own `PHCachingImageManager` to share what it prepares.
    public static func photoKit(_ manager: PHImageManager = .default()) -> PhotoKitImageLoader {
        PhotoKitImageLoader(manager: manager)
    }
}
