import Foundation

/// A face a source already knows by name (a person named in Photos), by where it is in the photo.
public struct NamedFace: Sendable, Hashable, Codable {
    /// Stable within the source: Photos' own id for the person.
    public var person: String
    public var name: String
    /// The library's owner.
    public var isOwner: Bool
    public var photo: String
    /// The face's centre as Photos keeps it: a share of the upright photo, counted from its bottom left.
    public var x: Double
    public var y: Double

    public init(person: String, name: String, isOwner: Bool, photo: String, x: Double, y: Double) {
        self.person = person
        self.name = name
        self.isOwner = isOwner
        self.photo = photo
        self.x = x
        self.y = y
    }

    /// The centre as a share from the top left, which is how `FaceBox` counts. Photos already keeps
    /// it in the upright photo whatever the EXIF orientation: turning it by the orientation as well
    /// put 42% of a library's named faces inside one of the index's face boxes, leaving it upright 97%.
    public var uprightCentre: (x: Double, y: Double) { (x, 1 - y) }
}
