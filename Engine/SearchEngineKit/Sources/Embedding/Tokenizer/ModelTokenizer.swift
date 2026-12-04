import Foundation

// MARK: - ModelTokenizer

protocol ModelTokenizer: Sendable {
    func tokenize(text: String) throws -> EncodedText
}
