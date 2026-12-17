@preconcurrency package import CoreML
import Foundation

// MARK: - ImageBatchInput

/// Carries a packed batch from the pack stage to the ANE-predict stage.
/// `@unchecked Sendable` because the only field that isn't trivially
/// Sendable is `multiArray` (an MLMultiArray reference), and the pipeline
/// hands ownership of that buffer from packer → predictor strictly: while
/// in flight, exactly one task touches it. The shared pool reclaims it
/// only after predict completes.
package struct ImageBatchInput: @unchecked Sendable {
    package let multiArray: MLMultiArray
    package let inputName: String
    package let realCount: Int
    package let fixedBatchSize: Int
}
