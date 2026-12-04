import Foundation
import IndexingPipelineKit
import SQLiteData

// MARK: - IndexStatusRequest

struct IndexStatusRequest: FetchKeyRequest {
    let corpusSignature: String

    func fetch(_ db: Database) throws -> IndexStatus {
        let pendingCount = try count(db, state: .pending)
        let processingCount = try count(db, state: .processing)
        let indexedCount = try count(db, state: .ready)
        let failedCount = try count(db, state: .failed)
        let lastUpdatedAt = try SearchAssetIndexStateRow
            .where { $0.corpusSignature.eq(#bind(corpusSignature)) }
            .select(\.updatedAt)
            .order { $0.updatedAt.desc() }
            .fetchOne(db) ?? .distantPast

        return IndexStatus(
            queuedCount: pendingCount + processingCount,
            indexedCount: indexedCount,
            failedCount: failedCount,
            isProcessing: processingCount > 0,
            lastUpdatedAt: lastUpdatedAt,
        )
    }

    private func count(_ db: Database, state: SearchIndexState) throws -> Int {
        try SearchAssetIndexStateRow
            .where {
                $0.state.eq(#bind(state))
                    && $0.corpusSignature.eq(#bind(corpusSignature))
            }
            .fetchCount(db)
    }
}
