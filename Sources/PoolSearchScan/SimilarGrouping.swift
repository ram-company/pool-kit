internal import Accelerate
import Foundation
public import PoolSearch
public import PoolSources

/// Gathers photos handed over oldest first into `SimilarGroup`s. A photo joins the open group it is most alike to,
/// at `minimumSimilarity` or more to one of its photos, while it was taken within `window` of that group's first
/// photo, so a series that drifts slowly never chains into one group. Only the photos of the last `window` are held.
@_spi(PoolCLI) public struct SimilarGrouping: Sendable {
    public let minimumSimilarity: Double
    public let window: Duration

    private struct Group {
        var start: Date
        var photos: [PhotoRecord]
        var vectors: [[Float]]
    }

    private var open: [Group] = []
    private var closed: [SimilarGroup] = []

    public init(minimumSimilarity: Double, window: Duration) {
        self.minimumSimilarity = minimumSimilarity
        self.window = window
    }

    /// The next photo, taken no earlier than the last, with its stored vector; one without a date is ignored.
    public mutating func add(_ photo: PhotoRecord, vector: UnsafeBufferPointer<Float16>) {
        guard let date = photo.creationDate else { return }
        close(before: date.addingTimeInterval(-window.seconds))
        let widened = Search<Never>.normalized(vector.map(Float.init))
        var best: (index: Int, similarity: Double)?
        for (index, group) in open.enumerated() {
            for stored in group.vectors where stored.count == widened.count {
                let similarity = Double(vDSP.dot(stored, widened))
                if similarity >= minimumSimilarity, similarity > best?.similarity ?? -.infinity { best = (index, similarity) }
            }
        }
        if let best {
            open[best.index].photos.append(photo)
            open[best.index].vectors.append(widened)
        } else {
            open.append(Group(start: date, photos: [photo], vectors: [widened]))
        }
    }

    /// The groups of two or more photos, in the order their first photos were taken.
    public mutating func finish() -> [SimilarGroup] {
        close(before: .distantFuture)
        return closed
    }

    private mutating func close(before cutoff: Date) {
        // Groups open in the order they start, so the ones to close lead.
        let ending = open.prefix { $0.start < cutoff }
        closed += ending.filter { $0.photos.count > 1 }.map { SimilarGroup(photos: $0.photos) }
        open.removeFirst(ending.count)
    }
}
