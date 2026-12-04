import Foundation

// MARK: - IndexableIterator

public nonisolated protocol IndexableIterator: Sendable {
    associatedtype Item: IndexableItem

    func currentItems() async throws -> [Item]?
    func items() -> AsyncStream<[Item]>
    func items(forIDs ids: Set<String>) async throws -> [String: Item]
}

extension IndexableIterator {
    public func currentItems() async throws -> [Item]? {
        nil
    }
}
