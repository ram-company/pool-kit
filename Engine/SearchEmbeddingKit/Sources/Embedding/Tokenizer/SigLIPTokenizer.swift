import Foundation

// MARK: - SigLIPTokenizer

struct SigLIPTokenizer: ModelTokenizer {

    // MARK: Static Properties

    private static let asciiPunctuationScalars = Set("!\"#$%&'()*+,-./:;<=>?@[\\]^`{|}~".unicodeScalars)

    var hasFullTokenizerAssets: Bool {
        tokenizer != nil
    }

    // MARK: Properties

    private let tokenizer: SentencePieceProcessor?
    private let maxLength: Int
    private let padTokenID: Int32 = 0
    private let eosTokenID: Int32 = 1

    // MARK: Static Functions

    @concurrent
    static func load(modelResourceName: String, modelResourceExtension: String, maxLength: Int) async throws -> SigLIPTokenizer {
        guard let tokenizerURL = ModelAssetResources.url(
            forResource: modelResourceName,
            withExtension: modelResourceExtension,
        ) else {
            return SigLIPTokenizer(tokenizer: nil, maxLength: maxLength)
        }

        let tokenizer = try SentencePieceProcessor(modelPath: tokenizerURL.path)
        return SigLIPTokenizer(tokenizer: tokenizer, maxLength: maxLength)
    }

    private static func canonicalized(_ text: String) -> String {
        let underscored = text.replacingOccurrences(of: "_", with: " ")
        var scalars = String.UnicodeScalarView()

        for scalar in underscored.unicodeScalars where !asciiPunctuationScalars.contains(scalar) {
            scalars.append(scalar)
        }

        return String(scalars)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: Functions

    func tokenize(text: String) throws -> EncodedText {
        guard let tokenizer else {
            throw EmbedderError.tokenizerResourcesMissing
        }

        let encoded = try tokenizer.encode(Self.canonicalized(text))
        var inputIDs = encoded.map(Int32.init)
        inputIDs.append(eosTokenID)

        if inputIDs.count > maxLength {
            inputIDs = Array(inputIDs.prefix(maxLength - 1))
            inputIDs.append(eosTokenID)
        }

        return padded(inputIDs: inputIDs)
    }

    private func padded(inputIDs: [Int32]) -> EncodedText {
        var ids = inputIDs
        var mask = Array(repeating: Int32(1), count: min(ids.count, maxLength))

        if ids.count < maxLength {
            ids.append(contentsOf: Array(repeating: padTokenID, count: maxLength - ids.count))
            mask.append(contentsOf: Array(repeating: Int32(0), count: maxLength - mask.count))
        } else if ids.count > maxLength {
            ids = Array(ids.prefix(maxLength))
        }

        return EncodedText(inputIDs: ids, attentionMask: mask)
    }
}

// MARK: - SentencePieceProcessor

/// `@unchecked Sendable`: wraps a thread-safe C SentencePiece handle that
/// is created once and read-only thereafter (no mutation across the
/// `encode` / `pieceID` calls). The handle is released in `deinit`.
/// Public for hosts that run other SentencePiece models (the `pool` CLI's optional models).
public final class SentencePieceProcessor: @unchecked Sendable {

    // MARK: Properties

    private let rawProcessor: UnsafeMutableRawPointer

    // MARK: Lifecycle

    public init(modelPath: String) throws {
        guard let processor = spm_new_sentencepiece_processor() else {
            throw EmbedderError.tokenizerResourcesMissing
        }

        let didLoad = modelPath.withCString { modelPathPointer in
            spm_load_model(processor, modelPathPointer)
        }

        guard didLoad else {
            spm_free_sentencepiece_processor(processor)
            throw EmbedderError.tokenizerResourcesMissing
        }

        rawProcessor = processor
    }

    deinit {
        spm_free_sentencepiece_processor(rawProcessor)
    }

    // MARK: Functions

    public func encode(_ text: String) throws -> [Int] {
        var size: CInt = 0
        let encodedPointer = text.withCString { textPointer in
            spm_encode(rawProcessor, textPointer, &size)
        }

        guard let encodedPointer else {
            throw EmbedderError.tokenizerResourcesMissing
        }

        defer { encodedPointer.deallocate() }

        let tokens = UnsafeBufferPointer(start: encodedPointer, count: Int(size))
        return tokens.map(Int.init)
    }
}

@_silgen_name("spm_new_sentencepiece_processor")
private func spm_new_sentencepiece_processor() -> UnsafeMutableRawPointer?

@_silgen_name("spm_free_sentencepiece_processor")
private func spm_free_sentencepiece_processor(_ processor: UnsafeMutableRawPointer)

@_silgen_name("spm_load_model")
private func spm_load_model(_ processor: UnsafeMutableRawPointer, _ modelPath: UnsafePointer<CChar>) -> Bool

@_silgen_name("spm_encode")
private func spm_encode(_ processor: UnsafeMutableRawPointer,
                        _ text: UnsafePointer<CChar>,
                        _ size: UnsafeMutablePointer<CInt>) -> UnsafeMutablePointer<CInt>?
