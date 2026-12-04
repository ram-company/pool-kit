import Foundation
@_spi(PoolCLI) import PoolFaceGrouping
@_spi(PoolCLI) import PoolFaces
import PoolFacesTesting
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolPeople
import Testing

@Suite struct PeopleTests {
    /// Two people with eight photos each, one face a photo.
    private func twoPeople() -> InMemoryPeopleIndex {
        let index = InMemoryPeopleIndex()
        var faces = MadeUpFaces()
        for person in 1...2 {
            for photo in 0..<8 { index.add(photo: "p\(person)-\(photo)", vector: faces.face(of: person)) }
        }
        return index
    }

    private func regroup(_ index: InMemoryPeopleIndex, _ record: PeopleRecord) throws -> People.GroupingSummary {
        try People.regroup(index: index, record: record, sources: ["made-up"]) { _, _ in PoolFaceGrouper(options: madeUpOptions) }
    }

    @Test func groupsAreMadeOnceUntilSomethingTheyWereMadeFromChanges() throws {
        let index = twoPeople()
        #expect(try regroup(index, PeopleRecord()).groups == 2)
        #expect(try regroup(index, PeopleRecord()).groups == 2)
        #expect(index.saves == 1)
    }

    /// A grouper in another process can fail: the groups and what they were made from stay as stored.
    @Test func aGrouperThatFailsLeavesTheStoredGroupingAsItWas() throws {
        struct Failing: FaceGrouper {
            var signature: String { "failing" }
            func groups(of faces: FacesToGroup, respecting said: FaceLabels) throws(FaceModelError) -> [[Int64]] {
                throw .unreadable("the program exited")
            }
        }
        let index = twoPeople()
        try regroup(index, PeopleRecord())
        let (groups, state) = (try index.faceGroups(), try index.peopleState())
        #expect(throws: GroupingError<IndexError>.grouper(.unreadable("the program exited"))) {
            try People.regroup(index: index, record: PeopleRecord(), sources: ["made-up"]) { _, _ in Failing() }
        }
        #expect(try index.faceGroups() == groups)
        #expect(try index.peopleState() == state)
        #expect(index.saves == 1)
    }

    /// Nothing may group the vectors now (the program that made them has moved on): their groups keep their numbers.
    @Test func vectorsNothingMayGroupNowKeepTheirStoredGroups() throws {
        let index = twoPeople()
        try regroup(index, PeopleRecord())
        let (groups, state) = (try index.faceGroups(), try index.peopleState())
        var faces = MadeUpFaces()
        index.add(photo: "p3-0", vector: faces.face(of: 3))
        let summary = try People.regroup(index: index, record: PeopleRecord(), sources: ["made-up"]) { _, _ in nil }
        #expect(summary.groups == 2 && summary.faces == 17)
        #expect(try index.faceGroups() == groups)
        #expect(try index.peopleState() == state)
        #expect(index.saves == 1)
    }

    @Test func aGrouperThatCannotBeMadeGroupsNothing() throws {
        let index = twoPeople()
        #expect(throws: GroupingError<IndexError>.grouper(.unreadable("not there"))) {
            try People.regroup(index: index, record: PeopleRecord(), sources: ["made-up"]) { _, _ throws(FaceModelError) -> (any FaceGrouper)? in
                throw .unreadable("not there")
            }
        }
        #expect(index.saves == 0)
    }

    @Test func aNamedGroupIsThatPersonWithAllItsPhotos() throws {
        let index = twoPeople()
        var record = PeopleRecord()
        try regroup(index, record)
        let empty = try People.current(index: index, record: record, sources: ["made-up"])
        #expect(empty.people.isEmpty)
        let group = try #require(empty.groups.first)
        try record.apply(.name(faces: empty.exemplars(of: group.faces), name: "Anna", merge: false))
        let named = try People.current(index: index, record: record, sources: ["made-up"])
        #expect(named.people.map(\.name) == ["Anna"])
        #expect(named.people.first?.photoRows.count == 8)
    }
}

/// `pool index --people` puts a grouping summary in its JSON document: its duration stays a number of seconds.
@Test func aGroupingSummaryReadsAndWritesItsDurationAsSeconds() throws {
    let document = Data(#"{"source":"sface","faces":4,"eligible":3,"grouped":2,"groups":1,"seconds":0.75}"#.utf8)
    let summary = try JSONDecoder().decode(People.GroupingSummary.self, from: document)
    #expect(summary.duration == .milliseconds(750))
    let written = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any])
    #expect(Set(written.keys) == ["source", "faces", "eligible", "grouped", "groups", "seconds"] && written["seconds"] as? Double == 0.75)
}
