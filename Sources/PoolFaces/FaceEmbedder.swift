internal import Accelerate
public import CoreGraphics
import Foundation
public import Vision

/// Turns the faces found in one photo into identity vectors. Every model sits behind this, so
/// which one runs is a choice made once (`FaceEmbedders`), not a branch in the reader.
public protocol FaceEmbedder: Sendable {
    /// Names the model in the index: `apple-faceprint`, `sface`.
    var source: String { get }
    /// What a pass is recorded under: photos read under another revision are read again.
    var revision: String { get }
    /// One entry for each face of `photo`, nil for a face it has no vector for. Nil instead of a
    /// list when it could not run on this photo at all: the photo is then read again another time.
    func vectors(for photo: FacePhoto) -> [FaceVector?]?
}

/// One face's identity vector, with what made it. Vectors of different sources or revisions are
/// never compared with each other.
public struct FaceVector: Sendable, Hashable {
    public var source: String
    /// What the model reports about itself; a new one means every vector is made again.
    public var revision: String
    public var confidence: Double?
    /// Unit length.
    public var values: [Float]

    public init(source: String, revision: String, confidence: Double?, values: [Float]) {
        self.source = source
        self.revision = revision
        self.confidence = confidence
        self.values = values
    }

    /// `vector` at unit length; a vector of zeros as it is.
    public static func normalized(_ vector: [Float]) -> [Float] {
        let norm = sqrt(vDSP.sumOfSquares(vector))
        return norm > 0 ? vDSP.divide(vector, norm) : vector
    }
}

/// One photo as the embedders see it. Vision's objects are not Sendable, so it lives inside one call.
public struct FacePhoto {
    public let image: CGImage
    public let handler: VNImageRequestHandler
    /// Faces with landmarks, pose and box; an embedder answers one entry for each, in this order.
    public let faces: [VNFaceObservation]

    public init(image: CGImage, handler: VNImageRequestHandler, faces: [VNFaceObservation]) {
        self.image = image
        self.handler = handler
        self.faces = faces
    }
}

@available(*, unavailable)
extension FacePhoto: Sendable { }

/// Which face embedders a host has besides the open models. macOS's own vector is not public API,
/// so this package never makes it: a host that has it hands it in, and without it a pass uses an open model.
@_spi(PoolCLI) public struct FaceEmbedders: Sendable {
    /// The source macOS's own vectors are stored under. Reading stored vectors needs only this name.
    public static let appleSourceID = "apple-faceprint"

    private let makeAppleEmbedder: @Sendable () -> (any FaceEmbedder)?

    public init(appleEmbedder: @escaping @Sendable () -> (any FaceEmbedder)?) {
        makeAppleEmbedder = appleEmbedder
    }

    /// macOS's own embedder, asked for only when a pass needs it: nil where the host has none or
    /// this macOS does not give the vector in the shape the host knows.
    public func appleEmbedder() -> (any FaceEmbedder)? { makeAppleEmbedder() }

    /// Whether this macOS gives its own face vector to this host.
    public var appleIsAvailable: Bool { appleEmbedder() != nil }
}

/// Why a face model could not be made ready, or could not read a photo.
public enum FaceModelError: Error, Sendable, Hashable {
    /// Its files are missing or in a shape this package does not read, or Core ML refused the model.
    case unreadable(String)
    /// It could not read this photo now; the photo stays unread for the next run.
    case readFailed(String)
}
