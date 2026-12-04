public import CoreGraphics
@_spi(PoolCLI) public import PoolIndex
internal import Vision

/// The text visible in a photo, read on-device by Apple Vision. Measured against open-source OCR
/// it found 99.5% of words in Latin and Cyrillic text; it cannot read Georgian.
@_spi(PoolCLI) public struct TextReader: TextReading {
    /// Small screenshot text needs far more than the model's 224.
    public let shortSide: CGFloat = 1024

    public init() { }

    public func text(in image: CGImage) async -> String? {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        guard let observations = try? await request.perform(on: image) else { return nil }
        return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
