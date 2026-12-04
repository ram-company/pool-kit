import Foundation

// MARK: - SearchDocumentResult

public struct SearchDocumentResult: Equatable, Identifiable, Sendable {
    public var id: String {
        document.id
    }

    public let document: SearchDocument
    public let score: Double
    public let textScore: Double
    public let vectorScore: Double
    public let matchedFields: [String]

    public init(document: SearchDocument,
                score: Double,
                textScore: Double,
                vectorScore: Double,
                matchedFields: [String] = []) {
        self.document = document
        self.score = score
        self.textScore = textScore
        self.vectorScore = vectorScore
        self.matchedFields = matchedFields
    }
}
