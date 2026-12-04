import Foundation

/// A rectangle as a share of the upright photo, origin at the top left.
public struct FaceBox: Sendable, Hashable, Codable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Intersection over union: 1 for the same box, 0 for boxes that do not touch.
    public func overlap(_ other: FaceBox) -> Double {
        let w = min(x + width, other.x + other.width) - max(x, other.x)
        let h = min(y + height, other.y + other.height) - max(y, other.y)
        guard w > 0, h > 0 else { return 0 }
        let shared = w * h
        return shared / (width * height + other.width * other.height - shared)
    }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px <= x + width && py >= y && py <= y + height
    }
}

/// Where a face is, in words that outlive the index: its photo and its box. What the person said
/// about a face is kept by anchor, so it finds the face again after the index is rebuilt or another
/// model reads the photo.
@_spi(PoolCLI) public struct FaceAnchor: Sendable, Hashable, Codable {
    /// The photo's id, unique across sources.
    public var photo: String
    public var box: FaceBox

    public init(photo: String, box: FaceBox) {
        self.photo = photo
        self.box = box
    }

    /// A box counts as the same face when it covers at least this much of the anchor's.
    public static let minimumOverlap = 0.5
}

/// A face as one read of a photo found it, before it has a row in the index.
public struct FoundFace: Sendable {
    public var box: FaceBox
    public var pixels: Int
    public var quality: Double?
    public var roll: Double?
    public var yaw: Double?
    public var pitch: Double?
    public var sharpness: Double?
    public var eyeOpenness: Double?
    public var vector: FaceVector?

    public init(
        box: FaceBox, pixels: Int, quality: Double?, roll: Double?, yaw: Double?, pitch: Double?, sharpness: Double?, eyeOpenness: Double?,
        vector: FaceVector?,
    ) {
        self.box = box
        self.pixels = pixels
        self.quality = quality
        self.roll = roll
        self.yaw = yaw
        self.pitch = pitch
        self.sharpness = sharpness
        self.eyeOpenness = eyeOpenness
        self.vector = vector
    }
}

/// One face as the index holds it. Every face of at least `FaceReader.minimumPixels` is kept;
/// whether it takes part in grouping is decided from these numbers each time (`FaceGate`).
public struct FaceRecord: Sendable, Hashable {
    /// The index's row: it changes when the index is rebuilt, so nothing the person said refers to it.
    public var id: Int64
    public var photoRow: Int64
    public var photo: String
    public var box: FaceBox
    /// The box's short side in pixels of the copy that was read.
    public var pixels: Int
    /// Vision's capture quality, 0 to 1: lit, sharp, centred.
    public var quality: Double?
    /// Radians. Yaw is the turn away from the camera, left or right.
    public var roll: Double?
    public var yaw: Double?
    public var pitch: Double?
    /// Variance of the Laplacian over the face at one size: higher is sharper.
    public var sharpness: Double?
    /// The eye opening over the eye's width, averaged over both eyes; nil when landmarks were not found.
    public var eyeOpenness: Double?
    /// How sure the vector's model was of it; nil for a model that does not say.
    public var confidence: Double?
    /// Whether this face has a vector from the source being read.
    public var hasVector = false

    public init(
        id: Int64, photoRow: Int64, photo: String, box: FaceBox, pixels: Int, quality: Double? = nil, roll: Double? = nil, yaw: Double? = nil,
        pitch: Double? = nil, sharpness: Double? = nil, eyeOpenness: Double? = nil, confidence: Double? = nil, hasVector: Bool = false,
    ) {
        self.id = id
        self.photoRow = photoRow
        self.photo = photo
        self.box = box
        self.pixels = pixels
        self.quality = quality
        self.roll = roll
        self.yaw = yaw
        self.pitch = pitch
        self.sharpness = sharpness
        self.eyeOpenness = eyeOpenness
        self.confidence = confidence
        self.hasVector = hasVector
    }

    @_spi(PoolCLI) public var anchor: FaceAnchor { FaceAnchor(photo: photo, box: box) }
}

/// Which faces shape the groups. A poorly lit or blurred face looks a little like everyone, and a
/// few of them are enough to chain two people into one group, so only good faces form groups; the
/// rest may join one afterwards. Nothing is deleted: a later, better gate needs no second read.
@_spi(PoolCLI) public struct FaceGate: Sendable, Hashable, Codable {
    public var minimumPixels: Int
    public var minimumQuality: Double
    /// Radians.
    public var maximumYaw: Double
    public var minimumSharpness: Double
    /// Apple drops a face whose vector it is less sure of than this.
    public var minimumConfidence: Double

    public init(minimumPixels: Int = 64, minimumQuality: Double = 0.4, maximumYaw: Double = .pi / 4, minimumSharpness: Double = 0, minimumConfidence: Double = 0.2) {
        self.minimumPixels = minimumPixels
        self.minimumQuality = minimumQuality
        self.maximumYaw = maximumYaw
        self.minimumSharpness = minimumSharpness
        self.minimumConfidence = minimumConfidence
    }

    /// Whether a face that fails the gate may still join a group it is clearly closest to: it needs
    /// a vector its model is sure enough of.
    public func mayJoin(_ face: FaceRecord) -> Bool {
        face.hasVector && (face.confidence ?? 1) >= minimumConfidence
    }

    public func admits(_ face: FaceRecord) -> Bool {
        face.hasVector && face.pixels >= minimumPixels && (face.quality ?? 0) >= minimumQuality && abs(face.yaw ?? 0) <= maximumYaw
            && (face.sharpness ?? .infinity) >= minimumSharpness && (face.confidence ?? 1) >= minimumConfidence
    }
}
