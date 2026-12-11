public import CoreGraphics
import Foundation
internal import ImageIO
internal import Photos
import PoolPhotoLibraryInternals
@_spi(PoolCLI) public import PoolSources
import Synchronization

extension PhotoLibrarySource {
    /// The ways PhotoKit hands over one photo's pixels, for a benchmark to compare on photos that
    /// are only in iCloud.
    public enum FetchStrategy: String, Sendable, Codable, CaseIterable {
        /// `requestImage` resized exactly: what the jobs use.
        case image
        /// `requestImage` with the fast resize, which may answer a little larger than asked.
        case imageFast
        /// `requestImageDataAndOrientation`: the encoded file, downsampled here.
        case imageData
        /// `PHAssetResourceManager.requestData` for the photo's own resource, downsampled here. Through
        /// another loader, the same as `imageData`.
        case resource
        /// The smallest copy iCloud holds that is large enough, else the photo's own resource.
        case derivative
    }

    public struct Fetched: Sendable {
        public var image: CGImage
        /// Bytes PhotoKit handed over, for the strategies that give the encoded file.
        public var bytes: Int?
    }

    /// The copy on this device when it is large enough, else one from iCloud. With the internals' smallest server copy,
    /// that copy. Without them the encoded download would be the photo's own file, so Photos is first asked for a picture
    /// at the job's size: on a Mac it fetched about twice as many photos a second (4.0 against 2.1 at 10 at once), at
    /// 1.1 MB each against 2.4–3.6 MB. Only what it answers too small (a stand-in for a small or oddly shaped photo, a
    /// long page capture resized too narrow to read) is fetched as the file; a download that fails or runs out of time
    /// waits for the next job.
    @concurrent
    public func jobImage(for asset: PhotoRecord, side: CGFloat, network: Bool) async -> CGImage? {
        if let photoKit = loader as? PhotoKitImageLoader {
            guard let resolved = try? await resolvedAsset(asset.id, timeout: .seconds(5)) else { return nil }
            let sized = PhotoKitImageLoader.sized(asset, by: resolved)
            func large(_ fetched: Fetched?) -> CGImage? {
                guard let image = fetched?.image, AssetSources.isJobSized(image, width: sized.pixelWidth, height: sized.pixelHeight, side: side) else { return nil }
                return image
            }
            if let image = large(await fetch(sized, asset: resolved, photoKit: photoKit, shortSide: side, strategy: .image, network: false, timeout: .seconds(5))) {
                return image
            }
            guard network, fetchesFromICloud, !Task.isCancelled else { return nil }
            if photoKit.internals == nil {
                let size = AssetSources.jobTargetSize(width: sized.pixelWidth, height: sized.pixelHeight, side: side)
                switch await Self.sizedDownload(size: size, side: side, of: sized, { (request: ImageRequest) async throws(ImageFailure) in
                    try await photoKit.image(for: resolved, request: request)
                }) {
                case .image(let image): return image
                case .gaveUp: return nil
                case .tooSmall: break
                }
            }
            guard !Task.isCancelled else { return nil }
            return large(await fetch(sized, asset: resolved, photoKit: photoKit, shortSide: side, strategy: .derivative, network: true, timeout: .seconds(60)))
        }
        guard case .success(let asset)? = try? await Self.within(.seconds(5), { [self] in await sized(asset) }) else { return nil }
        func large(_ fetched: Fetched?) -> CGImage? {
            guard let image = fetched?.image, AssetSources.isJobSized(image, width: asset.pixelWidth, height: asset.pixelHeight, side: side) else { return nil }
            return image
        }
        if let image = large(await fetch(sized: asset, shortSide: side, strategy: .image, network: false, timeout: .seconds(5))) { return image }
        guard network, fetchesFromICloud, !Task.isCancelled else { return nil }
        let size = AssetSources.jobTargetSize(width: asset.pixelWidth, height: asset.pixelHeight, side: side)
        let loader = loader
        switch await Self.sizedDownload(size: size, side: side, of: asset, { (request: ImageRequest) async throws(ImageFailure) in
            try await loader.image(for: asset, request: request)
        }) {
        case .image(let image): return image
        case .gaveUp: return nil
        case .tooSmall: break
        }
        guard !Task.isCancelled else { return nil }
        return large(await fetch(sized: asset, shortSide: side, strategy: .derivative, network: true, timeout: .seconds(60)))
    }

    /// What a download at the job's size came to.
    private enum SizedDownload {
        case image(CGImage)
        /// Photos answered, too small to read (a stand-in, a long capture resized too narrow), or could not draw it:
        /// the photo's file may still serve.
        case tooSmall
        /// Not in time, not reachable or gone: the file would fare no better now, and the next job tries again.
        case gaveUp
    }

    /// How long a sized download may take: on a Mac 95% came in 6 s, 20 at once.
    static let sizedDownloadTimeout = Duration.seconds(30)

    private static func sizedDownload(
        size: CGSize, side: CGFloat, of asset: PhotoRecord, _ load: @escaping @Sendable (ImageRequest) async throws(ImageFailure) -> CGImage,
    ) async -> SizedDownload {
        guard size.width > 0 else { return .gaveUp }
        let request = ImageRequest(size: size, allowsNetwork: true)
        switch try? await within(sizedDownloadTimeout, { () async throws(ImageFailure) in try await load(request) }) {
        case .success(let image)?:
            return AssetSources.isJobSized(image, width: asset.pixelWidth, height: asset.pixelHeight, side: side) ? .image(image) : .tooSmall
        case .failure(.unreadable)?: return .tooSmall
        case .failure?, nil: return .gaveUp
        }
    }

    /// One photo at `shortSide` through `strategy`, or nil when it is not there, the fetch failed
    /// or the timeout passed. Every strategy reads through the loader; the two encoded ones differ
    /// only on PhotoKit's.
    @concurrent
    public func fetch(_ asset: PhotoRecord, shortSide: CGFloat, strategy: FetchStrategy, network: Bool, timeout: Duration) async -> Fetched? {
        if let photoKit = loader as? PhotoKitImageLoader {
            guard let resolved = try? await resolvedAsset(asset.id, timeout: timeout) else { return nil }
            let sized = PhotoKitImageLoader.sized(asset, by: resolved)
            return await fetch(sized, asset: resolved, photoKit: photoKit, shortSide: shortSide, strategy: strategy, network: network, timeout: timeout)
        }
        guard case .success(let asset)? = try? await Self.within(timeout, { [self] in await sized(asset) }) else { return nil }
        return await fetch(sized: asset, shortSide: shortSide, strategy: strategy, network: network, timeout: timeout)
    }

    private func fetch(
        _ asset: PhotoRecord, asset resolved: PHAsset, photoKit: PhotoKitImageLoader,
        shortSide: CGFloat, strategy: FetchStrategy, network: Bool, timeout: Duration,
    ) async -> Fetched? {
        let size = AssetSources.jobTargetSize(width: asset.pixelWidth, height: asset.pixelHeight, side: shortSide)
        guard size.width > 0 else { return nil }
        switch strategy {
        case .image, .imageFast:
            let request = ImageRequest(size: size, resizesExactly: strategy == .image, allowsNetwork: network)
            guard case .success(let image)? = try? await Self.within(timeout, { () async throws(ImageFailure) in
                try await photoKit.image(for: resolved, request: request)
            }) else { return nil }
            return Fetched(image: image, bytes: nil)
        case .imageData, .resource, .derivative:
            let load: @Sendable () async throws(ImageFailure) -> Data = switch strategy {
            case .imageData: { () async throws(ImageFailure) in try await photoKit.imageData(for: resolved, allowsNetwork: network) }
            case .resource: { () async throws(ImageFailure) in try await photoKit.resourceData(for: resolved, shortSide: nil, allowsNetwork: network) }
            case .derivative:
                { () async throws(ImageFailure) in
                    try await photoKit.resourceData(for: resolved, shortSide: min(size.width, size.height), allowsNetwork: network)
                }
            default: { () async throws(ImageFailure) in try await photoKit.imageData(for: resolved, allowsNetwork: network) }
            }
            guard case .success(let data)? = try? await Self.within(timeout, load) else { return nil }
            return Self.downsampled(data, longSide: max(size.width, size.height)).map { Fetched(image: $0, bytes: data.count) }
        }
    }

    private func fetch(
        sized asset: PhotoRecord, shortSide: CGFloat, strategy: FetchStrategy, network: Bool, timeout: Duration,
    ) async -> Fetched? {
        let size = AssetSources.jobTargetSize(width: asset.pixelWidth, height: asset.pixelHeight, side: shortSide)
        guard size.width > 0 else { return nil }
        let loader = loader
        switch strategy {
        case .image, .imageFast:
            let request = ImageRequest(size: size, resizesExactly: strategy == .image, allowsNetwork: network)
            guard case .success(let image)? = try? await Self.within(timeout, { () async throws(ImageFailure) in
                try await loader.image(for: asset, request: request)
            }) else { return nil }
            return Fetched(image: image, bytes: nil)
        case .imageData, .resource, .derivative:
            let load: @Sendable () async throws(ImageFailure) -> Data = switch strategy {
            case .derivative:
                { () async throws(ImageFailure) in
                    try await loader.data(for: asset, request: ImageDataRequest(copy: .smallest(shortSide: min(size.width, size.height)), allowsNetwork: network))
                }
            default: { () async throws(ImageFailure) in try await loader.data(for: asset, request: ImageDataRequest(allowsNetwork: network)) }
            }
            guard case .success(let data)? = try? await Self.within(timeout, load) else { return nil }
            return Self.downsampled(data, longSide: max(size.width, size.height)).map { Fetched(image: $0, bytes: data.count) }
        }
    }

    private static func downsampled(_ data: Data, longSide: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide,
        ] as CFDictionary)
    }
}
