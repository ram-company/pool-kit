import Foundation
@_spi(PoolCLI) import PoolFaceGrouping
import PoolFaces
import Testing

@Suite struct PoolFaceGrouperTests {
    private func unit(_ degrees: Double) -> [Float] { [Float(cos(degrees * .pi / 180)), Float(sin(degrees * .pi / 180)), 0, 0] }

    private func face(_ id: Int64, quality: Double = 0.9, confidence: Double? = nil) -> FaceRecord {
        FaceRecord(id: id, photoRow: id, photo: "p\(id)", box: FaceBox(x: 0, y: 0, width: 0.2, height: 0.2), pixels: 100, quality: quality, confidence: confidence, hasVector: true)
    }

    @Test func goodFacesFormGroupsAndFacesTheGateOnlyLetsJoinGoWhereTheyAreClosest() {
        let good = (1...10).map { face(Int64($0)) }
        let angles = (0..<5).map { Double($0) * 0.2 } + (0..<5).map { 40 + Double($0) * 0.2 }
        // A poor face near the first group, a poor face nobody is near, and a face near the first group its model is unsure of.
        let poor = [face(101, quality: 0.1), face(102, quality: 0.1), face(103, confidence: 0.1)]
        let faces = FacesToGroup(faces: good + poor, dimension: 4, vectors: (angles + [2, 120, 1]).flatMap(unit))
        let grouper = PoolFaceGrouper(options: FaceGrouping.Options(link: 0.95, minimumNeighbours: 3, accept: 0.5, merge: 0.999, attach: 0.8, attachMargin: 0.05))
        #expect(grouper.groups(of: faces, respecting: FaceLabels()) == [[1, 2, 3, 4, 5, 101], [6, 7, 8, 9, 10]])
    }

    @Test func facesNamedForTwoPeopleNeverShareAGroup() {
        let faces = FacesToGroup(faces: (1...6).map { face(Int64($0)) }, dimension: 4, vectors: (0..<6).map { Double($0) * 0.1 }.flatMap(unit))
        let grouper = PoolFaceGrouper(options: FaceGrouping.Options(link: 0.95, minimumNeighbours: 2, accept: 0.5, merge: 0.999))
        #expect(grouper.groups(of: faces, respecting: FaceLabels()).count == 1)
        let said = FaceLabels(labels: [1: ["p1"], 2: ["p1"], 5: ["p2"], 6: ["p2"]], people: ["p1", "p2"])
        let groups = grouper.groups(of: faces, respecting: said)
        #expect(!groups.contains { $0.contains(1) && $0.contains(6) })
    }
}
