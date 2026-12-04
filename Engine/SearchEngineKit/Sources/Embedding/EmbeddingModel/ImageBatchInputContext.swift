@preconcurrency import CoreML
import Foundation

// MARK: - ImageBatchInputContext

struct ImageBatchInputContext: Sendable {
    let inputName: String
    let batchSize: Int
    let multiArray: MLMultiArray
}
