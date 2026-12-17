import Foundation

// MARK: - EncodedText

struct EncodedText: Equatable, Sendable {
    let inputIDs: [Int32]
    let attentionMask: [Int32]?
}
