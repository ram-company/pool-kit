public import AVFoundation
public import CoreGraphics
import Foundation

/// One sampled moment of a video, sized for the model.
public struct VideoFrame: Sendable {
    /// How far into the video it is.
    public var time: Duration
    public var image: CGImage
}

/// Samples a video every two seconds, at least three and at most sixteen frames, skipping the
/// first and last quarter second where clips are often black or shaky.
@_spi(PoolCLI) public enum VideoSampler: Sendable {
    static let interval = 2.0
    static let minimumFrames = 3
    static let maximumFrames = 16

    static func times(duration: Double) -> [Double] {
        guard duration > 0 else { return [0] }
        let start = min(0.25, duration / 4), end = max(start, duration - min(0.25, duration / 4))
        let count = min(maximumFrames, max(minimumFrames, Int(((end - start) / interval).rounded(.down)) + 1))
        guard count > 1 else { return [start] }
        let step = (end - start) / Double(count - 1)
        return (0..<count).map { start + Double($0) * step }
    }

    /// One frame for people to look at, at most `longSide` on the long side.
    @concurrent
    public static func frame(at url: URL, time: Duration, longSide: CGFloat) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: longSide, height: longSide)
        return try? await generator.image(at: CMTime(seconds: time.seconds, preferredTimescale: 600)).image
    }

    /// Frames from an AVAsset, the model's size on the short side, in time order. Missing frames are skipped.
    public static func frames(from asset: AVAsset, duration: Duration, width: Int, height: Int, side: CGFloat) async -> [VideoFrame] {
        let size = AssetSources.indexingTargetSize(width: width, height: height, side: side)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = size.width > 0 ? CGSize(width: max(size.width, size.height), height: max(size.width, size.height)) : CGSize(width: side * 3, height: side * 3)
        // Exact frames cost a decode from the previous keyframe; half a second either way is plenty here.
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var frames = [VideoFrame]()
        for await result in generator.images(for: times(duration: duration.seconds).map { CMTime(seconds: $0, preferredTimescale: 600) }) {
            if Task.isCancelled { break }
            if let image = try? result.image {
                frames.append(VideoFrame(time: (try? result.actualTime).flatMap(Duration.init) ?? Duration(result.requestedTime) ?? .zero, image: image))
            }
        }
        return frames
    }
}
