public import Foundation

// MARK: - IndexError

public enum IndexError: Error, LocalizedError, Sendable {
    case storageUnavailable
    case migrationFailed(underlying: any Error)
    case assetUnavailable(localIdentifier: String)

    public var errorDescription: String? {
        switch self {
        case .storageUnavailable:
            "Local search index storage is unavailable."
        case .migrationFailed(let underlying):
            "Local search index migration failed: \(underlying.localizedDescription)"
        // The text can reach a host's logs; under the every-photo scope the asset can be any photo, so it names none.
        case .assetUnavailable:
            "Photo library asset is unavailable."
        }
    }
}
