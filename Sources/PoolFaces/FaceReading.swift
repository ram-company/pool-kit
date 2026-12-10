public import CoreGraphics
import Foundation

/// Finds the faces in a photo and gives each its identity vector. A model brings its own detector,
/// so boxes and vectors come back together: the seam any lab's face model sits behind.
public protocol FaceReading: Sendable {
    /// Names the model wherever its vectors are kept: `sface`, `apple-faceprint`.
    var source: String { get }
    /// What a read is recorded under: photos read under another revision are read again.
    var revision: String { get }
    /// The faces of one upright image; empty when it has none. Throws when the photo could not be read
    /// now: it then stays unread and the next run reads it. Never fetches anything. Called for several
    /// photos at once; a reader that must limit that does so itself.
    func faces(in image: CGImage) async throws(FaceModelError) -> [FoundFace]
}

/// Groups one model's face vectors into people. Which faces form groups and which may only join one
/// is the grouper's call; what the person said is a constraint it never breaks.
public protocol FaceGrouper: Sendable {
    /// Changes whenever the same faces would group differently: the grouper's settings and its version.
    var signature: String { get }
    /// The groups, each as ascending face ids, ordered by their first face. A face in no group is no one yet.
    /// The answer depends only on what goes in, never on its order. Throws when no answer can be had now
    /// (a grouper in another process that exited): the stored grouping then stays as it was.
    func groups(of faces: FacesToGroup, respecting said: FaceLabels) throws(FaceModelError) -> [[Int64]]
}

/// Why faces could not be grouped: the index failed, or the grouper did.
public enum GroupingError<Failure: Error>: Error {
    case index(Failure)
    case grouper(FaceModelError)
}

extension GroupingError: Sendable where Failure: Sendable { }
extension GroupingError: Equatable where Failure: Equatable { }
extension GroupingError: Hashable where Failure: Hashable { }

/// The faces of one model at one revision that have a vector, with those vectors.
public struct FacesToGroup: Sendable {
    /// Ascending by id, each with `hasVector`.
    public var faces: [FaceRecord]
    public var dimension: Int
    /// One unit vector per face, row by row, in the order of `faces`.
    public var vectors: [Float]

    public init(faces: [FaceRecord], dimension: Int, vectors: [Float]) {
        precondition(vectors.count == faces.count * dimension, "one row of `dimension` values per face")
        self.faces = faces
        self.dimension = dimension
        self.vectors = vectors
    }

    public func vector(_ index: Int) -> ArraySlice<Float> { vectors[index * dimension..<(index + 1) * dimension] }
}

/// What the person said, as labels on faces: faces of one named person stay together, two people
/// never share a group, and labels called different stay apart.
public struct FaceLabels: Sendable, Hashable {
    /// Labels of the faces that carry any: a person's id, or a name for one side of a "different".
    public var labels: [Int64: Set<String>]
    /// Labels that are people.
    public var people: Set<String>
    /// Pairs of labels the person said are different people, each pair sorted.
    public var different: Set<[String]>
    /// Labels of faces taken out of a group: not a person of their own, only apart from the faces that stay.
    public var leaving: Set<String>

    public init(labels: [Int64: Set<String>] = [:], people: Set<String> = [], different: Set<[String]> = [], leaving: Set<String> = []) {
        self.labels = labels
        self.people = people
        self.different = different
        self.leaving = leaving
    }
}
