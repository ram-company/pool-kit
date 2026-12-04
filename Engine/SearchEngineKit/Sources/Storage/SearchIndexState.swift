import Foundation
import SQLiteData

// MARK: - SearchIndexState

enum SearchIndexState: String, CaseIterable, Codable, Equatable, QueryBindable, Sendable {
    case pending
    case processing
    case ready
    case failed
}
