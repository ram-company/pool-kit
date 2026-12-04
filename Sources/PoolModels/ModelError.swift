internal import Foundation

/// Why a search model could not be found, installed or loaded.
public enum ModelError: Error, Sendable, Hashable {
    /// No model goes by this id.
    case unknown(String)
    case notInstalled(String)
    /// Fetching the manifest or a file failed, and why.
    case downloadFailed(String)
    /// A downloaded file, by its path in the model, does not match the manifest's hash.
    case checksumMismatch(String)
    /// A file could not be written: a sentence.
    case unwritable(String)
    /// The model's files are there but would not load or run, and why.
    case loadFailed(String)
    /// Making a model's files from what it was given failed, and why.
    case conversionFailed(String)
    /// What the model was handed cannot be used: a sentence.
    case invalidArgument(String)
    case cancelled
}

extension ModelError {
    /// At a model boundary: a model error keeps its case, a cancellation stays one, and anything
    /// else is the model failing to load or run.
    public init(loading error: any Error) {
        self = switch error {
        case let error as ModelError: error
        case is CancellationError: .cancelled
        default: .loadFailed(error.localizedDescription)
        }
    }
}
