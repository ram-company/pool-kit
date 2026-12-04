@preconcurrency import CoreML
import Foundation

// MARK: - TextInputContext

struct TextInputContext: Sendable {
    let inputNames: [String]
    let textInputArray: MLMultiArray
    let attentionMaskArray: MLMultiArray
}
