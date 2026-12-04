public import CoreGraphics
@_spi(PoolCLI) public import PoolIndex

/// A reader with set answers: what `read` says for each image, nil for one it cannot read.
@_spi(PoolCLI) public struct FixedTextReader: TextReading {
    public let shortSide: CGFloat
    private let read: @Sendable (CGImage) -> String?

    public init(shortSide: CGFloat = 1024, _ read: @escaping @Sendable (CGImage) -> String?) {
        self.shortSide = shortSide
        self.read = read
    }

    /// The same text for every image.
    public init(text: String?, shortSide: CGFloat = 1024) {
        self.init(shortSide: shortSide) { _ in text }
    }

    public func text(in image: CGImage) async -> String? { read(image) }
}
