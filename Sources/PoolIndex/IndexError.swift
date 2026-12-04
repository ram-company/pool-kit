public import PoolCategories
public import PoolSources

/// What goes wrong in an index and its lock.
public enum IndexError: Error, Sendable, Hashable {
    /// The database or the file system failed, in its own words.
    case storage(String)
    /// The index holds migrations this build does not know: a newer build made it.
    case newerIndex
    /// Another process indexes this index; its process id, or 0 when it could not be read.
    case indexerRunning(pid: Int32)
    /// The lock file beside the index could not be opened, or a pass failed in a way nothing else names.
    case io(String)
    case cancelled
    /// A filter names something the index does not hold, with names close to it.
    case unknownName(Name, String, known: [String])
    /// Several albums go by this title; their ids.
    case ambiguousAlbum(String, ids: [String])

    /// What a filter names.
    public enum Name: String, Sendable, Hashable, CaseIterable {
        case place, category, album, event, source
    }
}

/// Why an indexing pass or job stopped: the index failed, a source failed, a category labeler
/// failed, or a collaborator handed in (the embedding backend, the place names, a job's work)
/// threw its `Failure`.
public enum IndexingError<Failure: Error>: Error {
    case index(IndexError)
    case source(SourceError)
    case photoLabeler(CategoryError)
    case screenshotLabeler(CategoryError)
    case failed(Failure)
    case cancelled
}

extension IndexingError: Sendable where Failure: Sendable { }
extension IndexingError: Equatable where Failure: Equatable { }
extension IndexingError: Hashable where Failure: Hashable { }
