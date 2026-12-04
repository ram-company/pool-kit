public import CoreGraphics
import Foundation
public import PoolFaces

/// Made-up face vectors: each person is a direction on the sphere, each face that direction with a
/// little noise. Seeded, so every run draws the same faces.
public struct MadeUpFaces: Sendable {
    public static let dimension = 32
    private var generator: SeededGenerator

    public init(seed: UInt64 = 7) {
        generator = SeededGenerator(state: seed)
    }

    /// A direction for person `number`; different people are about a right angle apart.
    public func direction(_ number: Int) -> [Float] {
        var one = SeededGenerator(state: UInt64(1_000 + number))
        return FaceVector.normalized((0..<Self.dimension).map { _ in one.gaussian() })
    }

    /// A face of `person`, `noise` away from their direction.
    public mutating func face(of person: Int, noise: Float = 0.04) -> [Float] {
        face(around: direction(person), noise: noise)
    }

    public mutating func face(around centre: [Float], noise: Float) -> [Float] {
        FaceVector.normalized(centre.map { $0 + noise * generator.gaussian() })
    }

    /// A unit vector between two people's directions.
    public func between(_ one: Int, _ other: Int, share: Float) -> [Float] {
        FaceVector.normalized(zip(direction(one), direction(other)).map { $0 * (1 - share) + $1 * share })
    }
}

/// A small generator with a seed: SplitMix64.
public struct SeededGenerator: RandomNumberGenerator, Sendable {
    public var state: UInt64

    public init(state: UInt64) {
        self.state = state
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    public mutating func gaussian() -> Float {
        let u = Float.random(in: 0.0001..<1, using: &self), v = Float.random(in: 0..<1, using: &self)
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
}

/// An embedder with a source and revision of your choosing that has no vector for any face.
public struct FixedFaceEmbedder: FaceEmbedder {
    public var source: String
    public var revision: String

    public init(source: String = "fixed", revision: String = "1") {
        self.source = source
        self.revision = revision
    }

    public func vectors(for photo: FacePhoto) -> [FaceVector?]? {
        photo.faces.map { _ in nil }
    }
}

/// A reader that answers from a closure, by image: the faces it gives, or nil for a photo it cannot read now.
public struct FixedFaceReader: FaceReading {
    public var source: String
    public var revision: String
    private let answer: @Sendable (CGImage) -> [FoundFace]?

    public init(source: String = "made-up", revision: String = "1", answer: @escaping @Sendable (CGImage) -> [FoundFace]?) {
        self.source = source
        self.revision = revision
        self.answer = answer
    }

    public func faces(in image: CGImage) async throws(FaceModelError) -> [FoundFace] {
        guard let faces = answer(image) else { throw .readFailed("made up") }
        return faces
    }
}
