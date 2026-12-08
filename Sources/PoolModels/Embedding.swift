import Foundation

/// A unit vector from a search model: what the index stores for a photo and what a search compares it with.
/// Only embeddings of one model compare; `model` is the signature its vectors are stored under.
public struct Embedding: Sendable, Hashable, Codable {
    public let model: String
    /// Unit length.
    public let values: [Float]

    /// `values` scaled to unit length; nil when they are empty or not all finite, or have no length.
    public init?(model: String, values: [Float]) {
        guard !values.isEmpty, values.allSatisfy(\.isFinite) else { return nil }
        let length = values.reduce(0) { $0 + Double($1) * Double($1) }.squareRoot()
        guard length > 0, length.isFinite else { return nil }
        self.model = model
        self.values = values.map { Float(Double($0) / length) }
    }

    /// Cosine similarity, -1...1: the number `Match.score`, `PhotoQuery.minimumScore` and watch bars use. Nil
    /// when the two come from different models or differ in length, since then nothing compares.
    public func similarity(to other: Embedding) -> Double? {
        guard model == other.model, values.count == other.values.count else { return nil }
        return zip(values, other.values).reduce(0) { $0 + Double($1.0) * Double($1.1) }
    }

    private enum CodingKeys: String, CodingKey {
        case model, values
    }

    /// Refuses a saved embedding whose values cannot be one.
    public init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        let model = try saved.decode(String.self, forKey: .model)
        guard let read = Embedding(model: model, values: try saved.decode([Float].self, forKey: .values)) else {
            throw DecodingError.dataCorruptedError(forKey: .values, in: saved, debugDescription: "Not a vector with a length.")
        }
        self = read
    }
}
