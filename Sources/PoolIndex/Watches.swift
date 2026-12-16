public import Foundation
public import PoolSources

/// How close a new photo must come to a watch's text to be one of its matches.
@frozen public enum WatchSensitivity: Sendable, Hashable, Codable {
    /// Fewer matches than `.standard`.
    case strict
    /// PoolKit's bar for the model in use.
    case standard
    /// More matches, more of them wrong.
    case loose
    /// The app's own bar: the similarity a photo's vector must reach, on the model's scale.
    case minimumScore(Double)
}

/// A query an app asked to be told about, as the index keeps it.
public struct Watch: Sendable, Hashable, Codable {
    /// The app's name for it, the same at every launch.
    public var id: String
    public var text: String
    public var sensitivity: WatchSensitivity
    /// Only photos added to the library from then on can be its matches.
    public var since: Date

    public init(id: String, text: String, sensitivity: WatchSensitivity, since: Date) {
        self.id = id
        self.text = text
        self.sensitivity = sensitivity
        self.since = since
    }
}

/// A new photo that matched a watch, kept in that watch's inbox until the app marks it read.
public struct WatchMatch: Sendable, Hashable, Codable, Identifiable {
    /// Unique to this match: the same photo found by another watch is another match.
    public var id: String
    public var watch: String
    public var photo: PhotoRecord
    /// The photo's similarity to the watch's text when it was found.
    public var score: Double
    public var foundAt: Date

    public init(id: String, watch: String, photo: PhotoRecord, score: Double, foundAt: Date) {
        self.id = id
        self.watch = watch
        self.photo = photo
        self.score = score
        self.foundAt = foundAt
    }
}

/// The watches an index keeps, the photos waiting to be checked against them, and each watch's inbox.
/// A photo waits from the commit that stores its vector, while any watch is stored.
@_spi(PoolCLI) public protocol WatchIndex<Failure>: Sendable {
    associatedtype Failure: Error
    func watches() throws(Failure) -> [Watch]
    /// Stores each watch not stored yet; one that is keeps its `since` and its inbox and takes the new text and sensitivity.
    func saveWatches(_ watches: [Watch]) throws(Failure)
    /// The watch and its inbox go.
    func removeWatch(_ id: String) throws(Failure)
    /// Photos waiting to be checked, by row, each with when the index first stored it (nil for a photo of its source's
    /// first listing) and, with `vectors`, its vector under the model the index was opened with (nil when it has none).
    func photosAwaitingWatches(limit: Int, vectors: Bool) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, firstStored: Date?, vector: [Float]?)]
    /// In one commit: stores `matches` (a photo already in a watch's inbox is not added again), ends the wait of
    /// `evaluated`, and keeps each watch's newest `keeping` matches.
    func saveWatchMatches(
        _ matches: [(id: String, watch: String, rowID: Int64, score: Double)], evaluated: [Int64], foundAt: Date, keeping: Int,
    ) throws(Failure)
    /// A watch's inbox, newest first.
    func watchMatches(_ watch: String, unreadOnly: Bool) throws(Failure) -> [WatchMatch]
    func markWatchMatchesRead(_ ids: [String]) throws(Failure)
}
