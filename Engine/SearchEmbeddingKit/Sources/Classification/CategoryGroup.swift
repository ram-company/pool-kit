import Foundation

// MARK: - CategoryGroup

/// A category album candidate: a class label and its member photos, ordered by
/// screenshot creation date from newest to oldest.
public struct CategoryGroup: Sendable, Identifiable {
    public var id: String {
        category
    }

    public let category: String
    public let localIdentifiers: [String]

    public init(category: String, localIdentifiers: [String]) {
        self.category = category
        self.localIdentifiers = localIdentifiers
    }
}
