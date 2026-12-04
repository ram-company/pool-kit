import Foundation

/// A claimed row paired with its resolved item, handed to a `PipelineWorker`.
public nonisolated struct ProcessedItem<Item: IndexableItem>: Sendable {
    public var id: String {
        claimed.id
    }

    public let claimed: ClaimedRow
    public let item: Item

    public init(claimed: ClaimedRow, item: Item) {
        self.claimed = claimed
        self.item = item
    }
}
