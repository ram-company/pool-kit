import Foundation
import SQLiteData

// MARK: - Auto-album candidate reads

extension SearchStore {

    /// A stored embedding eligible for auto-album matching.
    struct AutoAlbumCandidate: Sendable {
        let id: String
        let embedding: [Float]
        let updatedAt: Date
    }

    struct AutoAlbumCandidateCursor: Sendable {
        let updatedAt: Date
        let id: String
    }

    @Selection
    struct AutoAlbumCandidateRow: Sendable {
        let id: String
        let vector: Data
        let updatedAt: Date
    }

    /// Reads one keyset-paginated batch of current-corpus embeddings, ordered
    /// by `(updatedAt, id)` so a watermark survives ties and interruptions.
    /// `indexedAfter` bounds the scan to embeddings persisted after the
    /// caller's watermark.
    func autoAlbumCandidates(indexedAfter: Date?,
                             after cursor: AutoAlbumCandidateCursor?,
                             limit: Int) async throws -> [AutoAlbumCandidate] {
        guard limit > 0 else {
            return []
        }
        let signature = corpusSignature
        return try await database.read { db in
            let rows = try SearchEmbeddingRow
                .where { $0.corpusSignature.eq(#bind(signature)) }
                .where {
                    if let indexedAfter {
                        $0.updatedAt.gt(#bind(indexedAfter))
                    }
                }
                .where {
                    if let cursor {
                        $0.updatedAt.gt(#bind(cursor.updatedAt))
                            || ($0.updatedAt.eq(#bind(cursor.updatedAt)) && $0.id.gt(#bind(cursor.id)))
                    }
                }
                .order { ($0.updatedAt, $0.id) }
                .select { AutoAlbumCandidateRow.Columns(id: $0.id, vector: $0.vector, updatedAt: $0.updatedAt) }
                .limit(limit)
                .fetchAll(db)
            return rows.map { row in
                AutoAlbumCandidate(
                    id: row.id,
                    embedding: VectorCodec.vector(from: row.vector),
                    updatedAt: row.updatedAt,
                )
            }
        }
    }
}
