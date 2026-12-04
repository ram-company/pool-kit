@preconcurrency import CoreML
import Foundation

// MARK: - ImageBatchInput

/// Carries a packed batch from the pack stage to the ANE-predict stage.
/// `@unchecked Sendable` because the only field that isn't trivially
/// Sendable is `multiArray` (an MLMultiArray reference), and the pipeline
/// hands ownership of that buffer from packer → predictor strictly: while
/// in flight, exactly one task touches it. The shared pool reclaims it
/// only after predict completes.
struct ImageBatchInput: @unchecked Sendable {
    let multiArray: MLMultiArray
    let inputName: String
    let realCount: Int
    let fixedBatchSize: Int
}
