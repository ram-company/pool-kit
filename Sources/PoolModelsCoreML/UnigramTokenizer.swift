import Foundation

/// A SentencePiece Unigram tokenizer with nothing to load. MetaCLIP 2's vocabulary has 900,000
/// pieces: SentencePiece spends 0.9 s building its trie from them in every process, and parsing
/// the `tokenizer.json` form takes 0.85 s. A query only touches the pieces inside its own words,
/// so the converter writes the vocabulary as one sorted table, which is memory-mapped here and
/// binary-searched. The install checks it against the model's own tokenizer before using it.
///
/// The file: `count`, `maxPieceBytes`, `unknownScore` and a reserved word (4 bytes each), then
/// `count + 1` piece offsets, `count` ids, `count` scores, then the pieces' UTF-8 bytes, sorted.
struct UnigramTokenizer: Sendable {
    private let data: Data
    private let count: Int
    private let maxPieceBytes: Int
    private let unknownScore: Float
    private let start: Int?
    private let end: Int
    private let unknown: Int

    private var offsetsBase: Int { 16 }
    private var idsBase: Int { offsetsBase + (count + 1) * 4 }
    private var scoresBase: Int { idsBase + count * 4 }
    private var blobBase: Int { scoresBase + count * 4 }

    init(file: URL, start: Int?, end: Int, unknown: Int) throws {
        data = try Data(contentsOf: file, options: .alwaysMapped)
        guard data.count >= 16 else { throw CocoaError(.fileReadCorruptFile) }
        let header = data.withUnsafeBytes { raw in
            (raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self), raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self),
             raw.loadUnaligned(fromByteOffset: 8, as: Float.self))
        }
        count = Int(header.0)
        maxPieceBytes = Int(header.1)
        unknownScore = header.2
        self.start = start
        self.end = end
        self.unknown = unknown
        guard data.count >= 16 + (count + 1) * 4 + count * 8 else { throw CocoaError(.fileReadCorruptFile) }
    }

    func encode(_ text: String) -> [Int] {
        // SentencePiece normalizes with NFKC and marks each word's start with "▁".
        let normalized = text.precomposedStringWithCompatibilityMapping
        let words = normalized.split(whereSeparator: \.isWhitespace)
        let marker = Array("\u{2581}".utf8)
        var ids = start.map { [$0] } ?? []
        data.withUnsafeBytes { raw in
            for word in words { ids += best(marker + Array(word.utf8), in: raw) }
            // Trailing space leaves a word start with no word, which is a piece of its own.
            if normalized.last?.isWhitespace == true { ids += best(marker, in: raw) }
        }
        return ids + [end]
    }

    /// The split with the highest total score (Viterbi), as the tokenizers library computes it:
    /// starts in order, shorter pieces first, and a later path wins only when strictly better.
    private func best(_ bytes: [UInt8], in raw: UnsafeRawBufferPointer) -> [Int] {
        let boundaries = bytes.indices.filter { bytes[$0] & 0xC0 != 0x80 } + [bytes.count]
        var paths = [(score: Float, from: Int, id: Int)?](repeating: nil, count: boundaries.count)
        paths[0] = (0, 0, 0)
        for from in 0..<boundaries.count - 1 {
            guard let score = paths[from]?.score else { continue }
            var coveredOneCharacter = false
            for to in (from + 1)..<boundaries.count {
                let length = boundaries[to] - boundaries[from]
                if length > maxPieceBytes { break }
                guard let piece = lookup(bytes[boundaries[from]..<boundaries[to]], in: raw) else { continue }
                if to == from + 1 { coveredOneCharacter = true }
                if paths[to] == nil || score + piece.score > paths[to]!.score { paths[to] = (score + piece.score, from, piece.id) }
            }
            if !coveredOneCharacter, paths[from + 1] == nil || score + unknownScore > paths[from + 1]!.score {
                paths[from + 1] = (score + unknownScore, from, unknown)
            }
        }
        var ids = [Int]()
        var position = boundaries.count - 1
        while position > 0, let path = paths[position] {
            // Neighbouring unknown characters are one unknown token.
            if !(path.id == unknown && ids.last == unknown) { ids.append(path.id) }
            position = path.from
        }
        return ids.reversed()
    }

    private func lookup(_ piece: ArraySlice<UInt8>, in raw: UnsafeRawBufferPointer) -> (id: Int, score: Float)? {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            let from = Int(raw.loadUnaligned(fromByteOffset: offsetsBase + middle * 4, as: UInt32.self))
            let to = Int(raw.loadUnaligned(fromByteOffset: offsetsBase + (middle + 1) * 4, as: UInt32.self))
            // Offsets come from the file: a damaged table finds nothing rather than reading past it.
            guard from <= to, blobBase + to <= raw.count else { return nil }
            let candidate = UnsafeRawBufferPointer(rebasing: raw[(blobBase + from)..<(blobBase + to)])
            if candidate.lexicographicallyPrecedes(piece) {
                low = middle + 1
            } else if piece.lexicographicallyPrecedes(candidate) {
                high = middle
            } else {
                return (
                    Int(raw.loadUnaligned(fromByteOffset: idsBase + middle * 4, as: UInt32.self)),
                    raw.loadUnaligned(fromByteOffset: scoresBase + middle * 4, as: Float.self),
                )
            }
        }
        return nil
    }
}
