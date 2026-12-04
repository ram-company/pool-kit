import Foundation
@testable import PoolModelsCoreML
import Testing

@Suite struct UnigramTests {
    /// Pieces sorted by bytes, in the converter's table layout.
    private func tokenizer(_ pieces: [(String, Int, Float)]) throws -> UnigramTokenizer {
        let sorted = pieces.sorted { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) }
        var data = Data()
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
        append(UInt32(sorted.count)); append(UInt32(sorted.map { $0.0.utf8.count }.max() ?? 0)); append(Float(-30)); append(UInt32(0))
        var offset: UInt32 = 0
        append(offset)
        for piece in sorted { offset += UInt32(piece.0.utf8.count); append(offset) }
        for piece in sorted { append(UInt32(piece.1)) }
        for piece in sorted { append(piece.2) }
        for piece in sorted { data.append(contentsOf: Array(piece.0.utf8)) }
        let file = FileManager.default.temporaryDirectory.appending(path: "pool-pieces-\(UUID().uuidString).bin")
        try data.write(to: file)
        return try UnigramTokenizer(file: file, start: 0, end: 2, unknown: 3)
    }

    @Test func theBestScoringSplitWinsAndUnknownCharactersMerge() throws {
        let unigram = try tokenizer([
            ("\u{2581}", 6, -3), ("\u{2581}do", 10, -4), ("g", 11, -5), ("\u{2581}dog", 12, -6), ("\u{2581}d", 13, -8), ("og", 14, -9),
            ("s", 15, -2), ("\u{2581}пёс", 16, -7),
        ])
        #expect(unigram.encode("dog") == [0, 12, 2])
        #expect(unigram.encode("dogs  dog") == [0, 12, 15, 12, 2])
        #expect(unigram.encode("dog ") == [0, 12, 6, 2])
        #expect(unigram.encode("пёс") == [0, 16, 2])
        // "x" and "y" are in no piece: one unknown token for the run, after the word start.
        #expect(unigram.encode("xy") == [0, 6, 3, 2])
        #expect(unigram.encode("") == [0, 2])
    }
}
