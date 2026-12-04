import Foundation
import GRDB
import SQLiteData

// MARK: - Category persistence

extension SearchStore {

    /// A photo embedding that still needs a category label.
    struct CategoryCandidate: Sendable {
        let id: String
        let embedding: [Float]
    }

    @Selection
    struct CategoryCandidateRow: Sendable {
        let id: String
        let vector: Data
    }

    @Selection
    struct CategoryMemberRow: Sendable {
        let category: String
        let id: String
    }

    /// A computed category label to persist for a photo, with the SigLIP
    /// zero-shot second opinion when available.
    struct CategoryAssignment: Sendable {
        let id: String
        let category: String
        let confidence: Float
        let margin: Float
        let zeroShotCategory: String?
        let zeroShotTopScore: Float?
        let zeroShotMargin: Float?
    }

    /// Embeddings in the current corpus that still need a category label for the
    /// given classifier version. A photo qualifies when it has no label, its
    /// label was produced by an older model version, or the label was left over
    /// from a previous embedding space (corpus signature mismatch).
    /// `includeMissingZeroShot` also re-picks already-labeled photos whose
    /// zero-shot columns are missing or were computed with an older prompt
    /// `zeroShotRevision`, so a prompt change re-scores them. Callers pass
    /// `true` only when the zero-shot scorer is available, so a missing text
    /// model does not cause an endless re-pick.
    func embeddingsNeedingCategory(modelVersion: Int,
                                   limit: Int,
                                   includeMissingZeroShot: Bool,
                                   zeroShotRevision: Int) async throws -> [CategoryCandidate] {
        guard limit > 0 else {
            return []
        }
        let signature = corpusSignature
        return try await database.read { db in
            let rows = try SearchEmbeddingRow
                .where { $0.corpusSignature.eq(#bind(signature)) }
                .leftJoin(CategoryRow.all) { $0.id.eq($1.id) }
                .where { embedding, category in
                    let unlabeled = category.id.is(nil) || category.modelVersion.lt(#bind(modelVersion))
                    let staleCorpus = category.corpusSignature.neq(embedding.corpusSignature)
                    let needsLabel = unlabeled || staleCorpus
                    if includeMissingZeroShot {
                        let unscored = category.zeroShotCategory.is(nil) || category.zeroShotRevision.is(nil)
                        let staleZeroShot = unscored || category.zeroShotRevision.lt(#bind(zeroShotRevision))
                        needsLabel || staleZeroShot
                    } else {
                        needsLabel
                    }
                }
                .select { embedding, _ in
                    CategoryCandidateRow.Columns(id: embedding.id, vector: embedding.vector)
                }
                .limit(limit)
                .fetchAll(db)
            return rows.map { row in
                CategoryCandidate(
                    id: row.id,
                    embedding: VectorCodec.vector(from: row.vector),
                )
            }
        }
    }

    func pendingCategoryCount(modelVersion: Int) async throws -> Int {
        let signature = corpusSignature
        return try await database.read { db in
            try SearchEmbeddingRow
                .where { $0.corpusSignature.eq(#bind(signature)) }
                .leftJoin(CategoryRow.all) { $0.id.eq($1.id) }
                .where { embedding, category in
                    let unlabeled = category.id.is(nil) || category.modelVersion.lt(#bind(modelVersion))
                    let staleCorpus = category.corpusSignature.neq(embedding.corpusSignature)
                    unlabeled || staleCorpus
                }
                .select { embedding, _ in embedding.id.count() }
                .fetchOne(db) ?? 0
        }
    }

    /// Upserts category labels keyed by `localIdentifier`, stamping the store's
    /// current corpus signature and timestamp.
    func upsertCategories(_ assignments: [CategoryAssignment],
                          modelVersion: Int,
                          zeroShotRevision: Int) async throws {
        guard !assignments.isEmpty else {
            return
        }
        let signature = corpusSignature
        let timestamp = Date()
        try await database.write { db in
            for assignment in assignments {
                let storedRevision: Int? = assignment.zeroShotCategory == nil ? nil : zeroShotRevision
                try CategoryRow.insert {
                    CategoryRow.Draft(
                        id: assignment.id,
                        category: assignment.category,
                        confidence: Double(assignment.confidence),
                        margin: Double(assignment.margin),
                        modelVersion: modelVersion,
                        corpusSignature: signature,
                        updatedAt: timestamp,
                        zeroShotCategory: assignment.zeroShotCategory,
                        zeroShotTopScore: assignment.zeroShotTopScore.map(Double.init),
                        zeroShotMargin: assignment.zeroShotMargin.map(Double.init),
                        zeroShotRevision: storedRevision,
                    )
                } onConflict: {
                    $0.id
                } doUpdate: { record, excluded in
                    record.category = excluded.category
                    record.confidence = excluded.confidence
                    record.margin = excluded.margin
                    record.modelVersion = excluded.modelVersion
                    record.corpusSignature = excluded.corpusSignature
                    record.updatedAt = excluded.updatedAt
                    record.zeroShotCategory = excluded.zeroShotCategory
                    record.zeroShotTopScore = excluded.zeroShotTopScore
                    record.zeroShotMargin = excluded.zeroShotMargin
                    record.zeroShotRevision = excluded.zeroShotRevision
                }
                .execute(db)
            }
        }
        emitCategoryUpdate()
    }

    /// Category groups for recall: a photo joins its head category when the head
    /// is confident (confidence + margin gate) OR when the head and the SigLIP
    /// zero-shot vote agree on the category - a second, independent vote that
    /// rescues lower-confidence head labels, down to `agreementMinimumConfidence`.
    /// Members are ordered newest first so predefined albums match the recent
    /// screenshots feed. Confidence only breaks creation-date ties. No
    /// image↔image similarity (it over-pulls visually-alike screens).
    func enrichedCategoryGroups(options: CategoryGroupingOptions) async throws -> [CategoryGroup] {
        let signature = corpusSignature
        let minimumConfidence = Double(options.minimumConfidence)
        let minimumMargin = Double(options.minimumMargin)
        let agreementMinimumConfidence = Double(options.agreementMinimumConfidence)
        let pairs = try await database.read { db in
            try CategoryRow
                .join(SearchAssetRow.all) { $0.id.eq($1.id) }
                .where { category, _ in
                    category.corpusSignature.eq(#bind(signature))
                        && ((category.confidence.gte(#bind(minimumConfidence))
                                && category.margin.gte(#bind(minimumMargin)))
                            || (category.zeroShotCategory.eq(category.category)
                                && category.confidence.gte(#bind(agreementMinimumConfidence))))
                }
                .order { category, asset in
                    (category.category, asset.creationDate.desc(), category.confidence.desc(), category.id)
                }
                .select { category, _ in
                    CategoryMemberRow.Columns(category: category.category, id: category.id)
                }
                .fetchAll(db)
        }

        var membersByCategory = [String: [String]]()
        var categoryOrder = [String]()
        for pair in pairs {
            guard !options.excludedCategories.contains(pair.category) else {
                continue
            }
            if membersByCategory[pair.category] == nil {
                membersByCategory[pair.category] = []
                categoryOrder.append(pair.category)
            }
            membersByCategory[pair.category]?.append(pair.id)
        }

        return categoryOrder.compactMap { category in
            guard let members = membersByCategory[category], members.count >= options.minimumAlbumSize else {
                return nil
            }
            return CategoryGroup(category: category, localIdentifiers: members)
        }
    }
}
