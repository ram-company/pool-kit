internal import Accelerate
public import Foundation
@_spi(PoolCLI) public import PoolCategories

/// The category head for photos that are not screenshots: one linear layer over SigLIP 2 vectors,
/// trained on a decision model's labels. Screenshots have their own head.
@_spi(PoolCLI) public struct PhotoCategoryHead: CategoryLabeling {
    /// A photo saved without the screenshot flag that shows a screen: it goes to the screenshot head instead.
    public static let screenshot = CategoryLabel.screenshot

    public let revision: String
    public let labels: [String]
    let dimension: Int
    /// One row per label: `dimension` weights, then the bias.
    let weights: [Float]

    private struct File: Decodable {
        var revision: Int
        var dimension: Int
        var labels: [String]
        var weights: Data
    }

    /// The head's weights file: its revision, the vector size, the labels and Float16 rows.
    public init(json: Data) throws(CategoryError) {
        let file: File
        do { file = try JSONDecoder().decode(File.self, from: json) } catch { throw .unreadable("The photo category head is unreadable: \(error.localizedDescription)") }
        let values = file.weights.withUnsafeBytes { raw in raw.bindMemory(to: Float16.self).map(Float.init) }
        guard file.labels.count >= 2, values.count == file.labels.count * (file.dimension + 1) else {
            throw .unreadable("The photo category head's weights do not match its labels.")
        }
        (revision, dimension, labels, weights) = ("photo\(file.revision)", file.dimension, file.labels, values)
    }

    /// The categories a filter may name before any photo has one: every label but the screenshot one
    /// and "Other", which it never files.
    public var albumCategories: Set<String> {
        Set(labels.filter { $0 != Self.screenshot && $0 != "Other" })
    }

    public func labels(for vectors: [[Float]]) -> [CategoryLabel?] {
        vectors.map(label)
    }

    /// The best label for one vector, gated as screenshot labels are: sure enough, clear of the
    /// runner-up, and never "Other".
    public func label(_ vector: [Float]) -> CategoryLabel? {
        guard vector.count == dimension else { return nil }
        var scores = [Float](repeating: 0, count: labels.count)
        weights.withUnsafeBufferPointer { rows in
            for index in labels.indices {
                let row = UnsafeBufferPointer(rebasing: rows[index * (dimension + 1)..<index * (dimension + 1) + dimension])
                scores[index] = vDSP.dot(row, vector) + rows[index * (dimension + 1) + dimension]
            }
        }
        let peak = scores.max() ?? 0
        let exponentials = scores.map { exp($0 - peak) }
        let total = exponentials.reduce(0, +)
        let ranked = exponentials.indices.sorted { exponentials[$0] > exponentials[$1] }
        let confidence = exponentials[ranked[0]] / total
        let margin = confidence - exponentials[ranked[1]] / total
        let category = labels[ranked[0]]
        return CategoryLabel(
            category: category,
            inPool: CategoryGate.standard.admits(category, confidence: confidence, margin: margin),
            confidence: confidence, margin: margin, zeroShotCategory: nil,
        )
    }
}
