@preconcurrency import CoreML
import Foundation
import Synchronization

// MARK: - SigLIP2BasePatch16_224EmbeddingModel

final nonisolated class SigLIP2BasePatch16_224EmbeddingModel: CoreMLEmbeddingModel {

    // MARK: Static Properties

    static let modelID = "siglip2_base_patch16_224"

    static let modelDescriptor = EmbeddingModelDescriptor(
        imageBatchModelName: "siglip2_base_patch16_224_image_batch",
        // inputs_embeds variant: the 256k token-embedding table is an external
        // int8 file (CPU lookup) instead of a graph constant, so the model load
        // no longer specializes/pages-in ~187 MiB. See TokenEmbeddingTable.
        textModelName: "siglip2_base_patch16_224_text_embeds",
        textTokenCount: 64,
        imageSize: 224,
        dimension: 768,
    )

    static let tokenEmbeddingInt8ResourceName = "siglip2_base_patch16_224_text_token_embedding_int8"
    static let tokenEmbeddingScalesResourceName = "siglip2_base_patch16_224_text_token_embedding_scales"
    static let vocabularySize = 256_000

    static let modelCorpusSignature = [
        "siglip2_base_patch16_224_image_batch",
        "siglip2_base_patch16_224_image_batch",
        "siglip2_base_patch16_224_text",
        "sigLIPSentencePiece",
        "siglip2_tokenizer",
        "model",
        "no_tokenizer_merges",
        "no_tokenizer_merges_extension",
        "text_64",
        "image_224",
        "dimension_768",
        "openclip_vit_b_16_siglip2_webli",
        "gemma_sentencepiece_256000_64_attention_mask_canonicalize",
        "image_coreml_batch_rgb_0_255_mean_std_0_5",
        "photokit_short_side_224_fetch",
        "coreml_kmeans_palettized_8bit",
        "l2_normalized_768",
        "pool_local_search_siglip2_v2",
    ].joined(separator: "|")

    // MARK: Computed Properties

    nonisolated var id: String {
        Self.modelID
    }

    nonisolated var corpusSignature: String {
        Self.modelCorpusSignature
    }

    nonisolated var dimension: Int {
        Self.modelDescriptor.dimension
    }

    nonisolated var textTokenCount: Int {
        Self.modelDescriptor.textTokenCount
    }

    nonisolated var imageSize: Int {
        Self.modelDescriptor.imageSize
    }

    nonisolated var descriptor: EmbeddingModelDescriptor {
        Self.modelDescriptor
    }

    nonisolated var imageInputPreferredSubstrings: [String] {
        ["colorimage", "image"]
    }

    // MARK: Properties

    private let tokenizerCache = Mutex<(any ModelTokenizer)?>(nil)
    private let tokenizerLoads = KeyedTaskExecutor<String, any ModelTokenizer, any Error>()
    private let tokenEmbeddingTableCache = Mutex<TokenEmbeddingTable?>(nil)
    private let textResourceGeneration = Mutex<UInt64>(0)
    private let tokenEmbeddingTableLoads = KeyedTaskExecutor<String, TokenEmbeddingTable, any Error>()

    // MARK: Lifecycle

    init() { }

    // MARK: Static Functions

    private static func loadDefaultTokenizer() async throws -> any ModelTokenizer {
        let tokenizer = try await SigLIPTokenizer.load(
            modelResourceName: "siglip2_tokenizer",
            modelResourceExtension: "model",
            maxLength: modelDescriptor.textTokenCount,
        )

        guard tokenizer.hasFullTokenizerAssets else {
            throw EmbedderError.tokenizerResourcesMissing
        }

        return tokenizer
    }

    private static func loadTokenEmbeddingTable() throws -> TokenEmbeddingTable {
        guard let quantizedURL = ModelAssetResources.url(
            forResource: tokenEmbeddingInt8ResourceName,
            withExtension: "bin",
        ),
            let scalesURL = ModelAssetResources.url(
                forResource: tokenEmbeddingScalesResourceName,
                withExtension: "bin",
            ) else {
            throw EmbedderError.modelResourcesMissing
        }
        return try TokenEmbeddingTable(
            quantizedURL: quantizedURL,
            scalesURL: scalesURL,
            vocabSize: vocabularySize,
            dimension: modelDescriptor.dimension,
        )
    }

    private static func resolveEmbedsInputName(from names: [String]) -> String {
        names.first { $0.lowercased().contains("embed") } ?? "inputs_embeds"
    }

    // MARK: Functions

    func prepareTokenizer() async throws {
        _ = try await modelTokenizer()
    }

    /// A load already in flight publishes only if no release happened since it started.
    func releaseTextResources() {
        textResourceGeneration.withLock { $0 &+= 1 }
        tokenizerCache.withLock { $0 = nil }
        tokenEmbeddingTableCache.withLock { $0 = nil }
    }

    func makeTextInput(text: String, context: TextInputContext) async throws -> MLFeatureProvider {
        let tokenizer = try await modelTokenizer()
        let table = try await tokenEmbeddingTable()
        let encoded = try tokenizer.tokenize(text: text)

        // CPU token-embedding lookup: gather + dequantize each token's row into
        // `inputs_embeds [1, L, D]`. Padded positions collapse to id 0, matching
        // the exporter's `tokens * mask`.
        let length = descriptor.textTokenCount
        let mask = encoded.attentionMask
        var tokenIDs = [Int](repeating: 0, count: length)
        for index in 0..<min(length, encoded.inputIDs.count) where (mask?[index] ?? 1) != 0 {
            tokenIDs[index] = Int(encoded.inputIDs[index])
        }

        let embedsArray = try MLMultiArray(
            shape: [1, NSNumber(value: length), NSNumber(value: descriptor.dimension)],
            dataType: .float32,
        )
        table.fillEmbeddings(tokenIDs: tokenIDs, into: embedsArray)

        let inputName = Self.resolveEmbedsInputName(from: context.inputNames)
        return try MLDictionaryFeatureProvider(dictionary: [
            inputName: MLFeatureValue(multiArray: embedsArray)
        ])
    }

    // makeImageBatchInput / makeSingleImageInput use the default impls in
    // `CoreMLEmbeddingModel+Defaults.swift`.

    private func modelTokenizer() async throws -> any ModelTokenizer {
        if let tokenizer = tokenizerCache.withLock({ $0 }) {
            return tokenizer
        }

        let generation = textResourceGeneration.withLock { $0 }
        return try await tokenizerLoads.run(for: "tokenizer") {
            let loadedTokenizer = try await Self.loadDefaultTokenizer()
            if self.textResourceGeneration.withLock({ $0 }) == generation {
                self.tokenizerCache.withLock { $0 = loadedTokenizer }
            }
            return loadedTokenizer
        }
    }

    private func tokenEmbeddingTable() async throws -> TokenEmbeddingTable {
        if let table = tokenEmbeddingTableCache.withLock({ $0 }) {
            return table
        }

        let generation = textResourceGeneration.withLock { $0 }
        return try await tokenEmbeddingTableLoads.run(for: "token-embedding-table") {
            let loadedTable = try Self.loadTokenEmbeddingTable()
            if self.textResourceGeneration.withLock({ $0 }) == generation {
                self.tokenEmbeddingTableCache.withLock { $0 = loadedTable }
            }
            return loadedTable
        }
    }

}
