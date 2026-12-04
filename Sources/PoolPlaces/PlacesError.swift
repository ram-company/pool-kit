public import PoolDownloads

/// Why the place files could not be installed or read.
public enum PlacesError: Error, Sendable, Hashable {
    /// Downloading, checking or unpacking the archive failed, and why.
    case downloadFailed(String)
    /// Another copy of the archive was named on the network without its SHA-256.
    case unverifiedArchive
    /// The place files could not be read: a sentence.
    case failed(String)
    case cancelled

    public init(_ error: DownloadError) {
        self = switch error {
        case .failed(let reason): .downloadFailed(reason)
        case .cancelled: .cancelled
        }
    }
}
