package import Foundation

// MARK: - IndexingQueue

package enum IndexingQueue {

    // MARK: Types

    package enum Owner: Equatable, Sendable {
        case foreground(UUID)
        case background(UUID)

        package var rawValue: String {
            switch self {
            case .foreground(let id):
                "\(IndexingQueue.processOwnerPrefix)-foreground-\(id.uuidString)"
            case .background(let id):
                "\(IndexingQueue.processOwnerPrefix)-background-\(id.uuidString)"
            }
        }
    }

    package enum OwnerContext: Equatable, Sendable {
        case foreground
        case background
    }

    // MARK: Static Properties

    package static let maxRetainedImageBatchBuffers = min(
        max(ProcessInfo.processInfo.activeProcessorCount - 1, 2),
        3,
    )
    package static let maxConcurrentAssetPreparations = 10
    package static let assetLeaseDuration: TimeInterval = 120

    private static let ownerPrefix = "pool-local-search"
    /// A launch-scoped namespace distinguishes live in-process owners from
    /// leases orphaned by a terminated app process.
    private static let processOwnerPrefix = "\(ownerPrefix)-process-\(UUID().uuidString)"

    // MARK: Static Functions

    package static func makeOwner(context: OwnerContext) -> Owner {
        switch context {
        case .foreground:
            .foreground(UUID())
        case .background:
            .background(UUID())
        }
    }

    package static func isOwnedByCurrentProcess(_ owner: String?) -> Bool {
        owner?.hasPrefix("\(processOwnerPrefix)-") == true
    }

}
