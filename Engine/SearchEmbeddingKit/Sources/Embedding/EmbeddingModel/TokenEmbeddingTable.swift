import Accelerate
@preconcurrency import CoreML
import Foundation

// MARK: - TokenEmbeddingTable

/// CPU-side token-embedding lookup for the `inputs_embeds` text encoder.
///
/// The 256k x 768 token-embedding table lives as an external per-row-quantized
/// int8 file instead of inside the Core ML graph, so `MLModel.load` no longer
/// pages-in / device-specializes that ~187 MiB constant (the dominant cold-load
/// cost). This gathers + dequantizes the query's `length` token rows into a
/// `[1, length, dimension]` float32 buffer fed as `inputs_embeds`.
///
/// `@unchecked Sendable`: the int8 table is an immutable memory-mapped `Data`
/// and the scales are a frozen `[Float]`; both are read-only after init.
nonisolated final class TokenEmbeddingTable: @unchecked Sendable {

    // MARK: Properties

    let vocabSize: Int
    let dimension: Int

    /// Memory-mapped int8 table, row-major `[vocabSize * dimension]`. Only the
    /// touched rows page in per query (~96 KiB for 64 tokens).
    private let quantized: Data
    /// Per-row scales `[vocabSize]`; dequant is `row_fp = int8_row * scale`.
    private let scales: [Float]

    // MARK: Lifecycle

    init(quantizedURL: URL, scalesURL: URL, vocabSize: Int, dimension: Int) throws {
        self.vocabSize = vocabSize
        self.dimension = dimension

        let quantized = try Data(contentsOf: quantizedURL, options: .mappedIfSafe)
        guard quantized.count >= vocabSize * dimension else {
            throw EmbedderError.modelResourcesMissing
        }
        self.quantized = quantized

        let scaleData = try Data(contentsOf: scalesURL)
        let scales = scaleData.withUnsafeBytes { raw -> [Float] in
            raw.bindMemory(to: Float16.self).prefix(vocabSize).map { Float($0) }
        }
        guard scales.count >= vocabSize else {
            throw EmbedderError.modelResourcesMissing
        }
        self.scales = scales
    }

    // MARK: Functions

    /// Fills `array` (`[1, tokenIDs.count, dimension]`, float32) with the
    /// dequantized embedding for each token. Padded positions must already be
    /// reduced to id 0 by the caller (matching the exporter's `tokens * mask`).
    func fillEmbeddings(tokenIDs: [Int], into array: MLMultiArray) {
        let dimension = dimension
        let count = vDSP_Length(dimension)
        let out = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        quantized.withUnsafeBytes { raw in
            guard let tableBase = raw.bindMemory(to: Int8.self).baseAddress else {
                return
            }
            for (position, rawID) in tokenIDs.enumerated() {
                let id = (rawID >= 0 && rawID < vocabSize) ? rawID : 0
                var scale = scales[id]
                let rowPointer = tableBase + id * dimension
                let outPointer = out + position * dimension
                // int8 row -> float, then scale in place: two Accelerate passes
                // instead of `dimension` scalar Int8->Float multiplies per token.
                vDSP_vflt8(rowPointer, 1, outPointer, 1, count)
                vDSP_vsmul(outPointer, 1, &scale, outPointer, 1, count)
            }
        }
    }
}
