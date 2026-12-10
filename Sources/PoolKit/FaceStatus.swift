import PoolIndex
import Synchronization

/// Where finding faces and grouping them into people stands for an index directory, as `PhotoIndex.faces` reports it:
/// a value of its own beside `modelDownload`, `modelLoad` and `status`. It describes the last face run in this process,
/// whichever `PhotoIndex` of the directory started it.
public enum FaceStatus: Sendable, Hashable {
    /// No face run has started for the directory in this process.
    case notStarted
    /// Listing the library first, so faces need neither `prepare()` nor `index()`.
    case listingLibrary
    /// Reading faces: `read` of the `of` photos unread when it began, and the faces found in them.
    case reading(read: Int, of: Int, faces: Int)
    /// Held by the power setting after `read` of `of` photos; the faces read so far stay, and the next run reads the rest.
    case paused(IndexPause, read: Int, of: Int)
    /// Grouping every face found into people: no count, usually a few seconds.
    case grouping
    /// The run ended well.
    case done(FaceSummary)
    /// The run failed or was stopped with `error`, which the call threw too; a stop reads `indexing.cancelled`, also when
    /// PoolKit goes on with the run later. The faces saved so far stay. A call refused before it started changes nothing.
    case failed(PhotoIndexError)

    public static func == (one: FaceStatus, other: FaceStatus) -> Bool {
        switch (one, other) {
        case (.notStarted, .notStarted), (.listingLibrary, .listingLibrary), (.grouping, .grouping): true
        case (.reading(let a, let b, let c), .reading(let d, let e, let f)): a == d && b == e && c == f
        case (.paused(let a, let b, let c), .paused(let d, let e, let f)): a == d && b == e && c == f
        case (.done(let one), .done(let other)): one == other
        case (.failed(let one), .failed(let other)): one.code == other.code
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .notStarted: hasher.combine(0)
        case .listingLibrary: hasher.combine(1)
        case .reading(let read, let total, let faces): hasher.combine(2); hasher.combine(read); hasher.combine(total); hasher.combine(faces)
        case .grouping: hasher.combine(3)
        case .paused(let reason, let read, let total): hasher.combine(6); hasher.combine(reason); hasher.combine(read); hasher.combine(total)
        case .done(let summary): hasher.combine(4); hasher.combine(summary)
        case .failed(let error): hasher.combine(5); hasher.combine(error.code)
        }
    }
}
