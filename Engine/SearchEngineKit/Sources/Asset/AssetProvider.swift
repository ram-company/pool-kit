public import CoreGraphics
public import Foundation

// MARK: - AssetProvider

/// Supplies the framework with image pixels and asset metadata for an
/// opaque string identifier.
///
/// SearchEngineKit has no built-in concept of where images come from. Pool's
/// app provides a `PhotoKit`-backed conformer (`AssetService` from
/// `PoolBusinessKit`, bridged via an extension in the app); tests and
/// local benchmarks ship their own in-memory conformers without ever
/// linking `Photos`.
///
/// The framework round-trips the `id` value — whatever the caller writes
/// into `Index.add(localIdentifier:)` comes back here. In the Pool app
/// that's a `PHAsset.localIdentifier`. In a benchmark it could be a file
/// path or a content hash.
public protocol AssetProvider: Sendable {
    /// Returns an image resized to (approximately) `targetSize` for
    /// the asset with `id`, or `nil` if the asset can't be loaded.
    /// `nil` is recorded as `IndexError.assetUnavailable` in the index
    /// queue; the framework never throws from the load path.
    func image(for id: String, targetSize: CGSize) async -> PlatformImage?

    /// Returns presentation metadata for the given identifiers. Missing
    /// identifiers are simply omitted from the returned array. Order
    /// doesn't need to match the input.
    func assets(for ids: [String]) async -> [AssetInfo]

    /// Optional: prepare the asset source to deliver `ids` at `targetSize`
    /// soon. The indexing pipeline calls this for the next batch of
    /// assets *before* it asks for their images, so a PhotoKit-backed
    /// provider can warm its `PHCachingImageManager`. Defaults to no-op.
    func startPreheating(ids: [String], targetSize: CGSize) async

    /// Optional: signal that previously-preheated assets are no longer
    /// expected. Defaults to no-op.
    func stopPreheating(ids: [String], targetSize: CGSize) async
}

// MARK: - Default preheating no-ops

extension AssetProvider {
    public func startPreheating(ids _: [String], targetSize _: CGSize) async { }
    public func stopPreheating(ids _: [String], targetSize _: CGSize) async { }
}

// MARK: - AssetInfo

/// Metadata recorded into `SearchAssetRow` when an asset is added to the
/// index. Returned by `AssetProvider.assets(for:)`.
public nonisolated struct AssetInfo: Equatable, Identifiable, Sendable {
    public let id: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let creationDate: Date?
    public let modificationDate: Date?

    public init(id: String,
                pixelWidth: Int,
                pixelHeight: Int,
                creationDate: Date?,
                modificationDate: Date?) {
        self.id = id
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.creationDate = creationDate
        self.modificationDate = modificationDate
    }
}
