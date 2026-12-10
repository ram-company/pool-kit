import CoreGraphics
import Foundation
@_spi(PoolCLI) public import PoolSearch
@_spi(PoolCLI) public import PoolSources
import Vision

extension PhotoIndex {
    /// The bytes each photo takes in its source, by id: what deleting it frees, for an app that shows the
    /// space a clean-up saves. Photos counts every resource of a photo (a Live Photo's video and an edit's
    /// files too) and says it from macOS, iOS and visionOS 27; a folder gives each file's size. A photo
    /// whose source cannot say, or that the person no longer shares, is left out. While the library cannot
    /// say what it shares this throws that source error.
    @concurrent public func byteSizes(of photos: [PhotoRecord]) async throws(PhotoIndexError) -> [String: Int] {
        let shared = try await shared()
        var sizes = [String: Int]()
        for (sourceID, ofSource) in Dictionary(grouping: photos.filter(shared), by: \.source) {
            let source: any AssetSource
            do throws(SourceError) { source = try AssetSources.source(id: sourceID, photoLibrary: config.photoLibrary) } catch { continue }
            sizes.merge(await source.byteSizes(of: ofSource)) { first, _ in first }
        }
        return sizes
    }

    /// The photo of `group` to keep: among its favourites when it has any, else among all, the one Vision
    /// rates the best picture (its aesthetics score on a 512-pixel picture), the newer on a tie. A photo the
    /// person no longer shares, or whose picture cannot be loaded now, is passed over; `picture.missing`
    /// when none is left.
    @concurrent public func bestShot(in group: SimilarGroup) async throws(PhotoIndexError) -> PhotoRecord {
        let favourites = group.photos.filter(\.isFavorite)
        let candidates = favourites.isEmpty ? group.photos : favourites
        var best: (photo: PhotoRecord, rating: Double)?
        for photo in candidates {
            if Task.isCancelled { throw .picture(.cancelled) }
            let picture: CGImage
            do throws(PhotoIndexError) { picture = try await thumbnail(for: photo, fitting: CGSize(width: 512, height: 512)) } catch { continue }
            let rating = await config.ratePicture(picture) ?? -.infinity
            if let current = best {
                let newer = (photo.creationDate ?? .distantPast) >= (current.photo.creationDate ?? .distantPast)
                guard rating > current.rating || (rating == current.rating && newer) else { continue }
            }
            best = (photo, rating)
        }
        guard let best else { throw .picture(.missing) }
        return best.photo
    }
}

/// Vision's aesthetics score of a picture, -1 to 1: how well taken it is, sharpness and exposure among it.
enum PictureRating {
    static func rate(_ picture: CGImage) async -> Double? {
        guard let observation = try? await CalculateImageAestheticsScoresRequest().perform(on: picture) else { return nil }
        return Double(observation.overallScore)
    }
}
