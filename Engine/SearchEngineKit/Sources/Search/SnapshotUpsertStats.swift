import Foundation

struct SnapshotUpsertStats: Sendable {
    static let bulkRewriteThreshold = 500

    var isBulkRewrite: Bool {
        changedCount + repairedCount + removedCount >= Self.bulkRewriteThreshold
    }

    var hasWrites: Bool {
        changedCount > 0 || repairedCount > 0 || removedCount > 0
    }

    let scannedCount: Int
    let changedCount: Int
    let resetCount: Int
    let repairedCount: Int
    private(set) var removedCount = 0
    let writeDuration: Duration
    private(set) var removeDuration = Duration.zero
    var databaseBytes: Int64?
    var walBytes: Int64?

    mutating func recordRemoval(_ removal: AssetRemoval, fileSizes: StorageFileSizes) {
        removedCount = removal.removedCount
        removeDuration = removal.writeDuration
        databaseBytes = fileSizes.databaseBytes
        walBytes = fileSizes.walBytes
    }

    func logMessage(source: String) -> String {
        let databaseSize = databaseBytes.map { String($0) } ?? "unknown"
        let walSize = walBytes.map { String($0) } ?? "unknown"

        return "[SearchEngineKit] Snapshot upsert source=\(source) scanned=\(scannedCount) changed=\(changedCount) reset=\(resetCount) repaired=\(repairedCount) removed=\(removedCount) write_ms=\(milliseconds(for: writeDuration)) remove_ms=\(milliseconds(for: removeDuration)) db_bytes=\(databaseSize) wal_bytes=\(walSize)"
    }

    private func milliseconds(for duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return seconds * 1_000 + attoseconds / 1_000_000_000_000_000
    }
}
