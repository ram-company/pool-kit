public import Foundation

/// What a source's own history of changes says happened since a saved position.
public struct SourceChanges: Sendable {
    /// Photos added or changed since the position, as the source holds them now.
    public var changed: [PhotoRecord]
    /// Ids the history names that the source lists no longer: deleted, hidden, or not shared any more.
    public var removed: Set<String>
    /// How many photos the source lists now. An index that would hold another number after these
    /// changes was told too little, and lists everything instead.
    public var total: Int
    /// Where this history ends: saved in the same commit as the changes, and asked from next time.
    public var position: Data

    public init(changed: [PhotoRecord], removed: Set<String>, total: Int, position: Data) {
        self.changed = changed
        self.removed = removed
        self.total = total
        self.position = position
    }

    /// Every id a history names is settled by what the source holds now, whatever the history called
    /// the change: a photo it still lists is changed, one it does not is removed.
    public init(named ids: Set<String>, current: [PhotoRecord], total: Int, position: Data) {
        self.init(changed: current.filter { ids.contains($0.id) }, removed: ids.subtracting(current.map(\.id)), total: total, position: position)
    }
}
