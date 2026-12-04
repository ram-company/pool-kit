import Foundation

/// CLIP's byte-pair tokenizer, read from the model's own `tokenizer.json`. swift-transformers has no
/// CLIP tokenizer: its generic fallback drops the end-of-word marker, so every id comes out wrong.
struct CLIPTokenizer: Sendable {
    private let vocabulary: [String: Int]
    private let ranks: [String: Int]
    private let start: Int
    private let end: Int
    private let unknown: Int
    private let suffix: String

    private static let words = try! NSRegularExpression(pattern: #"'s|'t|'re|'ve|'m|'ll|'d|[\p{L}]+|[\p{N}]|[^\s\p{L}\p{N}]+"#)

    /// GPT-2's printable stand-in for each byte, which the vocabulary is written in.
    private static let byteSymbols: [String] = {
        let printable = Array(33...126) + Array(161...172) + Array(174...255)
        var symbols = [String](repeating: "", count: 256)
        var next = 256
        for byte in 0..<256 {
            if printable.contains(byte) {
                symbols[byte] = String(UnicodeScalar(UInt8(byte)))
            } else {
                symbols[byte] = String(UnicodeScalar(UInt32(next))!)
                next += 1
            }
        }
        return symbols
    }()

    private struct File: Decodable {
        struct Model: Decodable {
            let vocab: [String: Int]
            let merges: [[String]]
            let unk_token: String
            let end_of_word_suffix: String
        }

        struct Processor: Decodable {
            let cls: Token
            let sep: Token
        }

        /// `["<|startoftext|>", 49406]`.
        struct Token: Decodable {
            let id: Int

            init(from decoder: any Decoder) throws {
                var container = try decoder.unkeyedContainer()
                _ = try container.decode(String.self)
                id = try container.decode(Int.self)
            }
        }

        let model: Model
        let post_processor: Processor
    }

    init(folder: URL) throws {
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: folder.appending(path: "tokenizer.json")))
        vocabulary = file.model.vocab
        ranks = Dictionary(file.model.merges.enumerated().compactMap { index, pair in
            pair.count == 2 ? ("\(pair[0]) \(pair[1])", index) : nil
        }, uniquingKeysWith: { first, _ in first })
        start = file.post_processor.cls.id
        end = file.post_processor.sep.id
        unknown = vocabulary[file.model.unk_token] ?? end
        suffix = file.model.end_of_word_suffix
    }

    func encode(_ text: String) -> [Int] {
        let cleaned = text.precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        let range = NSRange(cleaned.startIndex..., in: cleaned)
        var ids = [start]
        for match in Self.words.matches(in: cleaned, range: range) {
            guard let wordRange = Range(match.range, in: cleaned) else { continue }
            ids += merge(cleaned[wordRange].utf8.map { Self.byteSymbols[Int($0)] }).map { vocabulary[$0] ?? unknown }
        }
        return ids + [end]
    }

    /// Joins the best-ranked neighbouring pair until no known pair is left.
    private func merge(_ symbols: [String]) -> [String] {
        var word = symbols
        guard !word.isEmpty else { return [] }
        word[word.count - 1] += suffix
        while word.count > 1 {
            var best: (rank: Int, index: Int)?
            for index in 0..<word.count - 1 {
                if let rank = ranks["\(word[index]) \(word[index + 1])"], rank < (best?.rank ?? .max) { best = (rank, index) }
            }
            guard let best else { break }
            let first = word[best.index], second = word[best.index + 1]
            var merged = [String]()
            var index = 0
            while index < word.count {
                if index < word.count - 1, word[index] == first, word[index + 1] == second {
                    merged.append(first + second)
                    index += 2
                } else {
                    merged.append(word[index])
                    index += 1
                }
            }
            word = merged
        }
        return word
    }
}
