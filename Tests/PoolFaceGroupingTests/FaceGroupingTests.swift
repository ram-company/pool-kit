import Foundation
import PoolFaceGrouping
import PoolFacesTesting
import Testing

@Suite struct FaceGroupingTests {
    /// Three people with twenty faces each, and five faces of five strangers.
    private func crowd() -> (vectors: [[Float]], people: [Int]) {
        var faces = MadeUpFaces()
        var vectors = [[Float]](), people = [Int]()
        for person in 1...3 {
            for _ in 0..<20 {
                vectors.append(faces.face(of: person))
                people.append(person)
            }
        }
        for stranger in 10..<15 {
            vectors.append(faces.face(of: stranger))
            people.append(stranger)
        }
        return (vectors, people)
    }

    @Test func eachPersonIsOneGroupAndStrangersSeenOnceAreInNone() {
        let (vectors, people) = crowd()
        let groups = FaceGrouping.groups(FaceGrouping.Faces(vectors), options: madeUpOptions)
        #expect(groups.count == 3)
        for group in groups {
            #expect(group.count == 20)
            #expect(Set(group.map { people[Int($0) - 1] }).count == 1)
        }
    }

    @Test func theOrderFacesComeInDoesNotChangeTheGroups() {
        let (vectors, _) = crowd()
        let ids = (1...Int64(vectors.count)).map(\.self)
        let expected = FaceGrouping.groups(FaceGrouping.Faces(ids: ids, dimension: MadeUpFaces.dimension, values: vectors.flatMap(\.self)), options: madeUpOptions)
        var generator = SeededGenerator(state: 99)
        for _ in 0..<3 {
            let order = ids.indices.shuffled(using: &generator)
            let shuffled = FaceGrouping.Faces(ids: order.map { ids[$0] }, dimension: MadeUpFaces.dimension, values: order.flatMap { vectors[$0] })
            #expect(FaceGrouping.groups(shuffled, options: madeUpOptions) == expected)
        }
    }

    /// Unit vectors on a circle, by angle: neighbours are faces within a few degrees.
    private func arc(_ degrees: [Double]) -> [[Float]] {
        degrees.map { [Float(cos($0 * .pi / 180)), Float(sin($0 * .pi / 180)), 0, 0] }
    }

    @Test func aFaceOnTheEdgeJoinsOnlyWhenTheFacesNearItAgree() {
        // Two knots of five faces 20 degrees apart; neighbours are within 9.75 degrees.
        let one = [0, 0.2, 0.4, 0.6, 0.8], other = [20, 20.2, 20.4, 20.6, 20.8]
        // Face 11 is near the last face of one knot and the first of the other; face 12 near two faces of the first knot only.
        let vectors = arc(one + other + [10.4, -9.5])
        let options = FaceGrouping.Options(link: Float(cos(9.75 * .pi / 180)), minimumNeighbours: 3, accept: 0.5, merge: 0.999)
        #expect(FaceGrouping.groups(FaceGrouping.Faces(vectors), options: options) == [[1, 2, 3, 4, 5, 12], [6, 7, 8, 9, 10]])
    }

    @Test func aPoorFaceJoinsOnlyTheGroupItIsClearlyClosestTo() {
        let good = FaceGrouping.Faces(knot(at: 0) + knot(at: 40))
        // Close to the first group; halfway between the two; and close to nobody.
        let weak = FaceGrouping.Faces(ids: [101, 102, 103], dimension: 4, values: arc([2, 20.4, 120]).flatMap(\.self))
        var options = FaceGrouping.Options(link: 0.95, minimumNeighbours: 3, accept: 0.5, merge: 0.999, attach: 0.8, attachMargin: 0.05)
        #expect(FaceGrouping.groups(good, weak: weak, options: options) == [[1, 2, 3, 4, 5, 101], [6, 7, 8, 9, 10]])
        // Poor faces never make a group of their own or pull two groups together.
        let crowd = FaceGrouping.Faces(ids: Array(201...210), dimension: 4, values: arc((0..<10).map { 19 + Double($0) * 0.3 }).flatMap(\.self))
        options.merge = 0.9
        #expect(FaceGrouping.groups(good, weak: crowd, options: options).map(\.count) == [5, 5])
        options.attach = 2
        #expect(FaceGrouping.groups(good, weak: weak, options: options).map(\.count) == [5, 5])
    }

    /// Two crowds of twenty faces and three faces between them, each near the edge of both crowds.
    @Test func aFewFacesBetweenTwoCrowdsDoNotChainThemIntoOne() {
        let one = (0..<20).map { Double($0) * 0.4 }, other = (0..<20).map { 24 + Double($0) * 0.4 }
        let vectors = arc(one + other + [15.6, 16, 16.4])
        // Neighbours are within 8.5 degrees: the faces between have six neighbours, the crowds' faces twenty.
        var options = FaceGrouping.Options(link: Float(cos(8.5 * .pi / 180)), minimumNeighbours: 3, accept: 0, merge: 0.9999)
        #expect(FaceGrouping.groups(FaceGrouping.Faces(vectors), options: options).map(\.count) == [43])
        // With the rule they shape nothing: two touch both crowds and join neither, the third touches only the second.
        options.density = 0.5
        #expect(FaceGrouping.groups(FaceGrouping.Faces(vectors), options: options) == [Array(1...20), Array(21...40) + [43]])
    }

    /// Four tight knots of faces on an arc, each knot a neighbour of the next: a chain from the
    /// first person to the last. The first grouping joins them; the stricter second pass must not.
    @Test func aChainOfLookAlikesDoesNotJoinTwoPeople() {
        // 25.5 degrees apart is similarity 0.9026: neighbours at 0.9, not at 0.905.
        let vectors = [0.0, 25.5, 51.0, 76.5].flatMap(knot)
        let options = FaceGrouping.Options(link: 0.9, minimumNeighbours: 3, accept: 0.9, merge: 0.99)
        let groups = FaceGrouping.groups(FaceGrouping.Faces(vectors), options: options)
        #expect(groups == [[1, 2, 3, 4, 5], [6, 7, 8, 9, 10], [11, 12, 13, 14, 15], [16, 17, 18, 19, 20]])
        // Without the width check the chain is one group.
        let loose = FaceGrouping.Options(link: 0.9, minimumNeighbours: 3, accept: 0, merge: 0.99)
        #expect(FaceGrouping.groups(FaceGrouping.Faces(vectors), options: loose).count == 1)
    }

    /// Two knots whose centres are close enough to merge.
    private func neighbours() -> FaceGrouping.Faces {
        FaceGrouping.Faces(knot(at: 0) + knot(at: 30))
    }

    /// Five faces within a degree of each other.
    private func knot(at degrees: Double) -> [[Float]] {
        arc((0..<5).map { degrees + Double($0) * 0.2 })
    }

    private let mergingOptions = FaceGrouping.Options(link: 0.95, minimumNeighbours: 3, accept: 0.5, merge: 0.85)

    @Test func groupsWithCloseCentresMerge() {
        #expect(FaceGrouping.groups(neighbours(), options: mergingOptions).map(\.count) == [10])
    }

    @Test func twoNamedPeopleNeverMerge() {
        var constraints = FaceGrouping.Constraints()
        constraints.labels = [1: ["p1"], 6: ["p2"]]
        constraints.people = ["p1", "p2"]
        #expect(FaceGrouping.groups(neighbours(), options: mergingOptions, constraints: constraints).map(\.count) == [5, 5])
        // One person named twice is still one person.
        constraints.labels = [1: ["p1"], 6: ["p1"]]
        #expect(FaceGrouping.groups(neighbours(), options: mergingOptions, constraints: constraints).map(\.count) == [10])
    }

    @Test func groupsSaidToBeDifferentNeverMerge() {
        var constraints = FaceGrouping.Constraints()
        constraints.labels = [2: ["different 4.0"], 7: ["different 4.1"]]
        constraints.different = [["different 4.0", "different 4.1"]]
        #expect(FaceGrouping.groups(neighbours(), options: mergingOptions, constraints: constraints).map(\.count) == [5, 5])
    }

    @Test func aGroupHoldingTwoNamedPeopleIsDivided() {
        // One loose crowd around two directions, close enough to come out as one group.
        let options = FaceGrouping.Options(link: 0.85, minimumNeighbours: 3, accept: 0.5, merge: 0.85)
        let faces = neighbours()
        #expect(FaceGrouping.groups(faces, options: options).map(\.count) == [10])
        var constraints = FaceGrouping.Constraints()
        constraints.labels = [1: ["p1"], 10: ["p2"]]
        constraints.people = ["p1", "p2"]
        #expect(FaceGrouping.groups(faces, options: options, constraints: constraints) == [[1, 2, 3, 4, 5], [6, 7, 8, 9, 10]])
    }

    @Test func aFaceOnOneSideOfADifferentAndTheOtherSideOfTheNextLeavesBoth() {
        // Ten faces close enough to be one group. Face 10 was said apart from the rest, then face 9 too, while 9 was still
        // among the rest of the first decision: 9 carries a label of each side, and neither single label stands for it.
        let options = FaceGrouping.Options(link: 0.85, minimumNeighbours: 3, accept: 0.5, merge: 0.85)
        let faces = neighbours()
        var constraints = FaceGrouping.Constraints()
        constraints.different = [["different 1.0", "different 1.1"], ["different 2.0", "different 2.1"]]
        for face in Int64(1)...9 { constraints.labels[face] = ["different 1.1"] }
        constraints.labels[10] = ["different 1.0"]
        for face in Int64(1)...8 { constraints.labels[face]?.insert("different 2.1") }
        constraints.labels[9]?.insert("different 2.0")
        let groups = FaceGrouping.groups(faces, options: options, constraints: constraints)
        #expect(groups.first { $0.contains(1) } == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(!groups.contains { $0.contains(9) && $0.contains(10) && $0.count > 2 })
    }

    @Test func aGroupKeepsItsNumberWhileFacesComeAndGo() {
        var next = 3
        // Group 1 grows, group 2 loses a face, and a new group appears.
        let numbers = FaceGrouping.numbered([[1, 2, 3, 9], [4, 5], [20, 21, 22, 23]], previous: [1: 1, 2: 1, 3: 1, 4: 2, 5: 2, 6: 2], next: &next)
        #expect(numbers == [1, 2, 3])
        #expect(next == 4)
    }

    @Test func aSplitGroupLeavesItsNumberWithTheLargerPartAndAMergeKeepsTheLargerNumber() {
        var next = 5
        let previous: [Int64: Int] = [1: 1, 2: 1, 3: 1, 4: 1, 5: 1, 6: 2, 7: 2, 8: 2]
        #expect(FaceGrouping.numbered([[1, 2, 3], [4, 5]], previous: previous, next: &next) == [1, 5])
        #expect(FaceGrouping.numbered([[1, 2, 3, 4, 5, 6, 7, 8]], previous: previous, next: &next) == [1])
        // A number once given is never given to another group.
        #expect(next == 6)
    }

    @Test func constraintSignaturesTellALabelWithASeparatorFromTwoLabels() {
        var one = FaceGrouping.Constraints(), two = FaceGrouping.Constraints()
        one.labels = [1: ["a,b"]]
        two.labels = [1: ["a", "b"]]
        #expect(one.signature != two.signature)
        // Ordinary ids keep the signature stored digests were made with.
        var ordinary = FaceGrouping.Constraints()
        ordinary.labels = [2: ["p1"], 1: ["p2", "d1"]]
        ordinary.people = ["p2", "p1"]
        ordinary.different = [["d1", "p1"]]
        #expect(ordinary.signature == "1=d1,p2;2=p1#p1,p2#d1|p1")
    }

    @Test func aWeakFaceNeverJoinsAnotherPersonsGroup() {
        // Four good faces of Anna, and a poor one that looks the same but was named Bob.
        let good = FaceGrouping.Faces(ids: [1, 2, 3, 4], dimension: 2, values: [1, 0, 1, 0, 1, 0, 1, 0])
        let weak = FaceGrouping.Faces(ids: [5, 6], dimension: 2, values: [1, 0, 1, 0])
        var constraints = FaceGrouping.Constraints()
        constraints.people = ["p1", "p2"]
        for id in [1, 2, 3, 4] as [Int64] { constraints.labels[id] = ["p1"] }
        constraints.labels[5] = ["p2"]
        let options = FaceGrouping.Options.tuned(for: "apple-faceprint")
        // The unnamed poor face still joins; the one named for someone else stays out.
        #expect(FaceGrouping.groups(good, weak: weak, options: options, constraints: constraints) == [[1, 2, 3, 4, 6]])
        #expect(FaceGrouping.groups(good, weak: weak, options: options) == [[1, 2, 3, 4, 5, 6]])
    }
}

extension FaceGrouping.Faces {
    /// Faces numbered from 1 in the order given.
    init(_ vectors: [[Float]]) {
        self.init(ids: (1...Int64(max(vectors.count, 1))).prefix(vectors.count).map(\.self), dimension: vectors.first?.count ?? 0, values: vectors.flatMap(\.self))
    }
}

/// The settings the made-up faces are grouped with: neighbours within about 30 degrees.
let madeUpOptions = FaceGrouping.Options(link: 0.85, minimumNeighbours: 3, accept: 0.6, merge: 0.85)
