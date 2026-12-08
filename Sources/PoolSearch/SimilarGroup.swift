public import PoolSources

/// Photos taken close together that look nearly the same: retakes, bursts, copies. Which one to keep is the
/// app's choice; each record carries what it may weigh (favourite, edits, size, date).
public struct SimilarGroup: Sendable, Hashable, Codable, Identifiable {
    /// The first photo's id.
    public let id: String
    /// Oldest first, two or more.
    public let photos: [PhotoRecord]

    public init(photos: [PhotoRecord]) {
        self.id = photos.first?.id ?? ""
        self.photos = photos
    }
}
