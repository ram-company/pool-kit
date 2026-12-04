@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolPeople
import Testing

@Suite struct PeopleRecordTests {
    private let anchor = FaceAnchor(photo: "a", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2))

    @Test func aNameIsKeptAsDataWithNothingATerminalWouldActOn() throws {
        var record = PeopleRecord()
        let named = try record.apply(.name(faces: [anchor], name: "  Anna\u{1B}[31m\n", merge: false))
        #expect(named.person?.name == "Anna[31m")
        #expect(throws: PeopleError.self) { try record.apply(.name(faces: [anchor], name: "   ", merge: false)) }
        #expect(throws: PeopleError.self) { try record.apply(.name(faces: [], name: "Bob", merge: false)) }
        // A name that reads like an option, a group or a face would be taken for one by the commands.
        for name in ["-x", "--cell=20000", "g12", "f340"] {
            #expect(throws: PeopleError.self) { try record.apply(.name(faces: [anchor], name: name, merge: false)) }
        }
        // A name that comes from Photos is cleaned the same way before it is kept.
        let adopted = try record.apply(.assign(faces: [anchor], to: .imported(ImportedPerson(key: "K-1", name: "Max\u{1B}[2J\n"))))
        #expect(adopted.person?.name == "Max[2J")
        #expect(try record.apply(.assign(faces: [anchor], to: .imported(ImportedPerson(key: "K-2", name: "--into")))).person?.name == "K-2")
    }
}
