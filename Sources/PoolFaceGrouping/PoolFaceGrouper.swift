@_spi(PoolCLI) public import PoolFaces

/// `FaceGrouping` behind `FaceGrouper`: faces the gate admits form groups, faces it only lets join
/// may join the group they are clearly closest to.
@_spi(PoolCLI) public struct PoolFaceGrouper: FaceGrouper {
    public var options: FaceGrouping.Options
    public var gate: FaceGate

    public init(options: FaceGrouping.Options, gate: FaceGate = FaceGate()) {
        self.options = options
        self.gate = gate
    }

    /// The settings measured for vectors of `source`.
    public static func tuned(for source: String, gate: FaceGate = FaceGate()) -> PoolFaceGrouper {
        PoolFaceGrouper(options: .tuned(for: source), gate: gate)
    }

    /// The options and the gate joined as a stored grouping's digest has always joined them, so no
    /// grouping stored before this type existed is made again.
    /// The split by conflicts between labels (PoolKit 0.5.1) groups differently from the split by a face's first label: groups made before it are made again.
    public var signature: String { "\(options)\u{1F}\(gate)\u{1F}split 2" }

    public func groups(of faces: FacesToGroup, respecting said: FaceLabels) -> [[Int64]] {
        var strong = (ids: [Int64](), values: [Float]()), weak = (ids: [Int64](), values: [Float]())
        for (index, face) in faces.faces.enumerated() {
            if gate.admits(face) {
                strong.ids.append(face.id)
                strong.values += faces.vector(index)
            } else if gate.mayJoin(face) {
                weak.ids.append(face.id)
                weak.values += faces.vector(index)
            }
        }
        return FaceGrouping.groups(
            FaceGrouping.Faces(ids: strong.ids, dimension: faces.dimension, values: strong.values),
            weak: FaceGrouping.Faces(ids: weak.ids, dimension: faces.dimension, values: weak.values),
            options: options, constraints: FaceGrouping.Constraints(said))
    }
}

extension FaceGrouping.Constraints {
    public init(_ said: FaceLabels) {
        self.init()
        labels = said.labels
        people = said.people
        different = said.different
        leaving = said.leaving
    }

    /// The same constraints as a grouper takes them.
    public var said: FaceLabels { FaceLabels(labels: labels, people: people, different: different, leaving: leaving) }
}
