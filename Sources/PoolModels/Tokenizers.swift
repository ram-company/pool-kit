public import Foundation

/// Turns text into a model's token ids.
@_spi(PoolCLI) public protocol TextTokenizer: Sendable {
    func encode(_ text: String) throws -> [Int]
}

/// The tokenizers a converted model may bring that this package does not read itself. The host
/// hands one in; a model that needs one it lacks fails to load.
@_spi(PoolCLI) public protocol TokenizerLoading: Sendable {
    /// The SentencePiece model in `file`, giving SentencePiece's own piece ids.
    func sentencePiece(at file: URL) throws -> any TextTokenizer
    /// The tokenizer the Hugging Face files in `folder` describe.
    func tokenizer(in folder: URL) async throws -> any TextTokenizer
}
