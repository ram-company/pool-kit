import Foundation
public import GRDB
import SQLiteData

// MARK: - SearchMigrator

enum SearchMigrator {
    static func registerMigrations(on migrator: inout DatabaseMigrator) {
        migrator.registerMigration("Create pool local search tables") { db in
            try #sql(
                """
                CREATE TABLE IF NOT EXISTS "poolLocalSearchAssets" (
                  "id" TEXT PRIMARY KEY NOT NULL,
                  "localIdentifier" TEXT NOT NULL UNIQUE,
                  "pixelWidth" INTEGER NOT NULL,
                  "pixelHeight" INTEGER NOT NULL,
                  "creationDate" TEXT,
                  "modificationDate" TEXT,
                  "indexedAt" TEXT,
                  "corpusSignature" TEXT NOT NULL,
                  "failureReason" TEXT
                ) STRICT
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE TABLE IF NOT EXISTS "poolLocalSearchEmbeddings" (
                  "id" TEXT PRIMARY KEY NOT NULL,
                  "vector" BLOB NOT NULL,
                  "dimension" INTEGER NOT NULL,
                  "corpusSignature" TEXT NOT NULL,
                  "updatedAt" TEXT NOT NULL
                ) STRICT
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE TABLE IF NOT EXISTS "poolLocalSearchAssetIndexStates" (
                  "id" TEXT PRIMARY KEY NOT NULL,
                  "localIdentifier" TEXT NOT NULL UNIQUE,
                  "state" TEXT NOT NULL,
                  "corpusSignature" TEXT NOT NULL,
                  "failureReason" TEXT,
                  "leaseOwner" TEXT,
                  "leaseExpiresAt" TEXT,
                  "attemptCount" INTEGER NOT NULL DEFAULT 0,
                  "nextAttemptAt" TEXT,
                  "updatedAt" TEXT NOT NULL
                ) STRICT
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchAssets_localIdentifier"
                ON "poolLocalSearchAssets" ("localIdentifier")
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Create pool local search index status table") { _ in }

        migrator.registerMigration("Create pool local search asset index states") { db in
            try #sql(
                """
                CREATE TABLE IF NOT EXISTS "poolLocalSearchAssetIndexStates" (
                  "id" TEXT PRIMARY KEY NOT NULL,
                  "localIdentifier" TEXT NOT NULL UNIQUE,
                  "state" TEXT NOT NULL,
                  "corpusSignature" TEXT NOT NULL,
                  "failureReason" TEXT,
                  "leaseOwner" TEXT,
                  "leaseExpiresAt" TEXT,
                  "attemptCount" INTEGER NOT NULL DEFAULT 0,
                  "nextAttemptAt" TEXT,
                  "updatedAt" TEXT NOT NULL
                ) STRICT
                """
            )
            .execute(db)
            try Self.ensureSearchAssetIndexStateLeaseColumns(db)

            let now = Date()
            let assetRows = try SearchAssetRow.fetchAll(db)
            for row in assetRows {
                let existing = try SearchAssetIndexStateRow.find(row.id).fetchOne(db)
                let state: SearchIndexState =
                    if let existing {
                        existing.state
                    } else if row.failureReason != nil {
                        .failed
                    } else if row.indexedAt != nil {
                        .ready
                    } else {
                        .pending
                    }
                try SearchAssetIndexStateRow.insert {
                    SearchAssetIndexStateRow.Draft(
                        id: row.id,
                        localIdentifier: row.localIdentifier,
                        state: state,
                        corpusSignature: row.corpusSignature,
                        failureReason: row.failureReason,
                        leaseOwner: nil,
                        leaseExpiresAt: nil,
                        attemptCount: 0,
                        nextAttemptAt: nil,
                        updatedAt: row.indexedAt ?? now,
                    )
                } onConflict: {
                    $0.id
                } doUpdate: { record, excluded in
                    record.localIdentifier = excluded.localIdentifier
                    record.state = excluded.state
                    record.corpusSignature = excluded.corpusSignature
                    record.failureReason = excluded.failureReason
                    record.leaseOwner = excluded.leaseOwner
                    record.leaseExpiresAt = excluded.leaseExpiresAt
                    record.attemptCount = excluded.attemptCount
                    record.nextAttemptAt = excluded.nextAttemptAt
                    record.updatedAt = excluded.updatedAt
                }
                .execute(db)
            }
        }

        migrator.registerMigration("Add pool local search planning indexes") { db in
            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchAssetIndexStates_state_corpus_updatedAt"
                ON "poolLocalSearchAssetIndexStates" ("state", "corpusSignature", "updatedAt")
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchEmbeddings_corpus_dimension"
                ON "poolLocalSearchEmbeddings" ("corpusSignature", "dimension")
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchAssets_creationDate"
                ON "poolLocalSearchAssets" ("creationDate")
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Remove legacy local search single asset jobs") { db in
            try #sql(
                """
                UPDATE "poolLocalSearchAssets"
                SET "failureReason" = NULL
                WHERE "failureReason" IS NOT NULL
                """
            )
            .execute(db)

            let now = Date()
            try #sql(
                """
                UPDATE \(SearchAssetIndexStateRow.self)
                SET \(quote: "state") = \(bind: SearchIndexState.pending.rawValue),
                    \(quote: "failureReason") = NULL,
                    \(quote: "updatedAt") = \(bind: now)
                WHERE \(quote: "state") = \(bind: SearchIndexState.failed.rawValue)
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Reset local search failed states after batch job migration") { db in
            try #sql(
                """
                UPDATE "poolLocalSearchAssets"
                SET "failureReason" = NULL
                WHERE "failureReason" IS NOT NULL
                """
            )
            .execute(db)

            let now = Date()
            try #sql(
                """
                UPDATE \(SearchAssetIndexStateRow.self)
                SET \(quote: "state") = \(bind: SearchIndexState.pending.rawValue),
                    \(quote: "failureReason") = NULL,
                    \(quote: "updatedAt") = \(bind: now)
                WHERE \(quote: "state") = \(bind: SearchIndexState.failed.rawValue)
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Add local search index leases") { db in
            try Self.ensureSearchAssetIndexStateLeaseColumns(db)

            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchAssetIndexStates_claim"
                ON "poolLocalSearchAssetIndexStates" ("state", "corpusSignature", "nextAttemptAt", "leaseExpiresAt", "updatedAt")
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Use local identifiers as local search IDs") { db in
            try #sql(
                """
                UPDATE "poolLocalSearchEmbeddings"
                SET "id" = (
                  SELECT "localIdentifier"
                  FROM "poolLocalSearchAssets"
                  WHERE "poolLocalSearchAssets"."id" = "poolLocalSearchEmbeddings"."id"
                )
                WHERE EXISTS (
                  SELECT 1
                  FROM "poolLocalSearchAssets"
                  WHERE "poolLocalSearchAssets"."id" = "poolLocalSearchEmbeddings"."id"
                    AND "poolLocalSearchAssets"."localIdentifier" != "poolLocalSearchEmbeddings"."id"
                )
                """
            )
            .execute(db)

            try #sql(
                """
                UPDATE "poolLocalSearchAssetIndexStates"
                SET "id" = "localIdentifier"
                WHERE "id" != "localIdentifier"
                """
            )
            .execute(db)

            try #sql(
                """
                UPDATE "poolLocalSearchAssets"
                SET "id" = "localIdentifier"
                WHERE "id" != "localIdentifier"
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Create pool local search document embeddings") { db in
            try #sql(
                """
                CREATE TABLE IF NOT EXISTS "poolLocalSearchDocumentEmbeddings" (
                  "id" TEXT PRIMARY KEY NOT NULL,
                  "scopeID" TEXT NOT NULL,
                  "documentID" TEXT NOT NULL,
                  "localIdentifier" TEXT NOT NULL,
                  "documentVersion" TEXT NOT NULL,
                  "embeddingTextHash" TEXT NOT NULL,
                  "vector" BLOB NOT NULL,
                  "dimension" INTEGER NOT NULL,
                  "corpusSignature" TEXT NOT NULL,
                  "updatedAt" TEXT NOT NULL
                ) STRICT
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE UNIQUE INDEX IF NOT EXISTS "idx_poolLocalSearchDocumentEmbeddings_scope_document"
                ON "poolLocalSearchDocumentEmbeddings" ("scopeID", "documentID")
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchDocumentEmbeddings_scope_corpus_dimension"
                ON "poolLocalSearchDocumentEmbeddings" ("scopeID", "corpusSignature", "dimension")
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Create pool local search synced documents index states") { db in
            try #sql(
                """
                CREATE TABLE IF NOT EXISTS "poolLocalSearchSyncedDocumentsIndexStates" (
                  "id" TEXT PRIMARY KEY NOT NULL,
                  "scopeID" TEXT NOT NULL,
                  "tileLocalIdentifier" TEXT NOT NULL,
                  "contentSignature" TEXT NOT NULL,
                  "state" TEXT NOT NULL,
                  "corpusSignature" TEXT NOT NULL,
                  "failureReason" TEXT,
                  "leaseOwner" TEXT,
                  "leaseExpiresAt" TEXT,
                  "attemptCount" INTEGER NOT NULL DEFAULT 0,
                  "nextAttemptAt" TEXT,
                  "updatedAt" TEXT NOT NULL
                ) STRICT
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchSyncedDocumentsIndexStates_claim"
                ON "poolLocalSearchSyncedDocumentsIndexStates"
                ("scopeID", "state", "corpusSignature", "nextAttemptAt", "leaseExpiresAt", "updatedAt")
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchSyncedDocumentsIndexStates_tile"
                ON "poolLocalSearchSyncedDocumentsIndexStates" ("scopeID", "tileLocalIdentifier")
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Create pool local search tile categories") { db in
            try #sql(
                """
                CREATE TABLE IF NOT EXISTS "poolLocalSearchTileCategories" (
                  "id" TEXT PRIMARY KEY NOT NULL,
                  "category" TEXT NOT NULL,
                  "confidence" REAL NOT NULL,
                  "margin" REAL NOT NULL,
                  "modelVersion" INTEGER NOT NULL,
                  "corpusSignature" TEXT NOT NULL,
                  "updatedAt" TEXT NOT NULL
                ) STRICT
                """
            )
            .execute(db)

            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchTileCategories_category_corpus"
                ON "poolLocalSearchTileCategories" ("category", "corpusSignature")
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Add zero-shot columns to tile categories") { db in
            try #sql(#"ALTER TABLE "poolLocalSearchTileCategories" ADD COLUMN "zeroShotCategory" TEXT"#).execute(db)
            try #sql(#"ALTER TABLE "poolLocalSearchTileCategories" ADD COLUMN "zeroShotTopScore" REAL"#).execute(db)
            try #sql(#"ALTER TABLE "poolLocalSearchTileCategories" ADD COLUMN "zeroShotMargin" REAL"#).execute(db)
        }

        migrator.registerMigration("Add zero-shot revision to tile categories") { db in
            try #sql(#"ALTER TABLE "poolLocalSearchTileCategories" ADD COLUMN "zeroShotRevision" INTEGER"#).execute(db)
        }

        migrator.registerMigration("Index embeddings by corpus and updatedAt") { db in
            try #sql(
                """
                CREATE INDEX IF NOT EXISTS "idx_poolLocalSearchEmbeddings_corpus_updatedAt"
                ON "poolLocalSearchEmbeddings" ("corpusSignature", "updatedAt")
                """
            )
            .execute(db)
        }

        migrator.registerMigration("Retry exact legacy local search CoreML batch prediction failures") { db in
            try Self.retryExactLegacyCoreMLBatchPredictionFailures(db)
        }
    }

    /// Older builds persisted only CoreML's top-level localized description,
    /// which omitted the nested background-GPU marker. Retry that exact legacy
    /// message once without matching other errors that merely share its prefix.
    static func retryExactLegacyCoreMLBatchPredictionFailures(_ db: Database,
                                                              at date: Date = Date()) throws {
        let legacyFailureReason = CoreMLPredictionError.asynchronousBatchPredictionFailurePrefix

        try #sql(
            """
            UPDATE \(SearchAssetRow.self)
            SET \(quote: "failureReason") = NULL,
                \(quote: "indexedAt") = NULL
            WHERE \(SearchAssetRow.id) IN (
              SELECT \(SearchAssetIndexStateRow.id)
              FROM \(SearchAssetIndexStateRow.self)
              WHERE \(SearchAssetIndexStateRow.state) = \(bind: SearchIndexState.failed.rawValue)
                AND \(SearchAssetIndexStateRow.failureReason) = \(bind: legacyFailureReason)
            )
            """
        )
        .execute(db)

        try #sql(
            """
            UPDATE \(SearchAssetIndexStateRow.self)
            SET \(quote: "state") = \(bind: SearchIndexState.pending.rawValue),
                \(quote: "failureReason") = NULL,
                \(quote: "leaseOwner") = NULL,
                \(quote: "leaseExpiresAt") = NULL,
                \(quote: "nextAttemptAt") = NULL,
                \(quote: "updatedAt") = \(bind: date)
            WHERE \(SearchAssetIndexStateRow.state) = \(bind: SearchIndexState.failed.rawValue)
              AND \(SearchAssetIndexStateRow.failureReason) = \(bind: legacyFailureReason)
            """
        )
        .execute(db)
    }

    private static func ensureSearchAssetIndexStateLeaseColumns(_ db: Database) throws {
        let columns = Set(try Row.fetchAll(
            db,
            sql: #"PRAGMA table_info("poolLocalSearchAssetIndexStates")"#,
        ).compactMap { $0["name"] as String? })

        if !columns.contains("leaseOwner") {
            try #sql(
                """
                ALTER TABLE "poolLocalSearchAssetIndexStates"
                ADD COLUMN "leaseOwner" TEXT
                """
            )
            .execute(db)
        }

        if !columns.contains("leaseExpiresAt") {
            try #sql(
                """
                ALTER TABLE "poolLocalSearchAssetIndexStates"
                ADD COLUMN "leaseExpiresAt" TEXT
                """
            )
            .execute(db)
        }

        if !columns.contains("attemptCount") {
            try #sql(
                """
                ALTER TABLE "poolLocalSearchAssetIndexStates"
                ADD COLUMN "attemptCount" INTEGER NOT NULL ON CONFLICT REPLACE DEFAULT 0
                """
            )
            .execute(db)
        }

        if !columns.contains("nextAttemptAt") {
            try #sql(
                """
                ALTER TABLE "poolLocalSearchAssetIndexStates"
                ADD COLUMN "nextAttemptAt" TEXT
                """
            )
            .execute(db)
        }
    }
}

public func registerPoolLocalSearchMigrations(on migrator: inout DatabaseMigrator) {
    SearchMigrator.registerMigrations(on: &migrator)
}
