public import Foundation
@_spi(PoolCLI) public import PoolFaces

/// Someone the person named.
@_spi(PoolCLI) public struct Person: Sendable, Hashable, Codable, Identifiable {
    /// `p1`, `p2`…: never reused, so an old decision cannot point at a newer person.
    public var id: String
    public var name: String
    /// Left out of listings; the person's photos still match by name.
    public var hidden = false
    /// The face shown for the person; the best shot when nil.
    public var cover: FaceAnchor?
    /// The id a source has for the same person (someone named in Photos), once a decision joined them.
    public var imported: String?

    public init(id: String, name: String, hidden: Bool = false, cover: FaceAnchor? = nil, imported: String? = nil) {
        self.id = id
        self.name = name
        self.hidden = hidden
        self.cover = cover
        self.imported = imported
    }
}

/// Faces or a person, as one side of "these are different people".
@frozen @_spi(PoolCLI) public enum PeopleSubject: Sendable, Hashable, Codable {
    case person(String)
    case faces([FaceAnchor])
}

/// One thing the person said, kept as said: who, and which faces by anchor. Decisions are only ever
/// appended; taking one back appends an `undo` that names it.
@_spi(PoolCLI) public struct PeopleDecision: Sendable, Hashable, Codable, Identifiable {
    @frozen public enum Kind: Sendable, Hashable, Codable {
        /// These faces are this person.
        case assign(person: String, faces: [FaceAnchor])
        /// These faces are not this person.
        case reject(person: String, faces: [FaceAnchor])
        /// This person is not in this photo, whatever faces it has.
        case rejectPhoto(person: String, photo: String)
        /// `from` and `into` are one person, who goes by `into`.
        case merge(from: String, into: String)
        /// Never the same person: not merged, not suggested.
        case different(PeopleSubject, PeopleSubject)
        /// Not someone the person cares about: left out of listings and suggestions.
        case ignore(faces: [FaceAnchor])
        /// The decision with this id no longer holds.
        case undo(Int)
        /// This person goes by `to` from now on; `from` is what they went by before.
        case rename(person: String, from: String, to: String)
    }

    public var id: Int
    public var date: Date
    public var kind: Kind
    /// Set on a `different` whose first faces were taken out of a group the second stay in: they no longer
    /// count as on a side with those faces in an earlier decision. Nil in records written before it.
    public var leaves: Bool?
}

/// A person a source already names, for checking a new name against and for joining.
@_spi(PoolCLI) public struct ImportedPerson: Sendable, Hashable, Codable {
    /// The source's own id for the person.
    public var key: String
    public var name: String
    public var isOwner: Bool

    public init(key: String, name: String, isOwner: Bool = false) {
        self.key = key
        self.name = name
        self.isOwner = isOwner
    }
}

/// Whom a change is about: a person of the record, or one a source names that the record has not met.
@_spi(PoolCLI) public enum PersonReference: Sendable, Hashable {
    case known(String)
    case imported(ImportedPerson)
}

/// One side of "these are different people", as a command gives it.
@_spi(PoolCLI) public enum SubjectReference: Sendable, Hashable {
    case person(PersonReference)
    case faces([FaceAnchor])
}

/// What a command asks the record to take down.
@_spi(PoolCLI) public enum PeopleChange: Sendable, Hashable {
    /// These faces are a person called `name`: a new person, or with `merge` the one already called that.
    case name(faces: [FaceAnchor], name: String, merge: Bool)
    case assign(faces: [FaceAnchor], to: PersonReference)
    case merge(from: PersonReference, into: PersonReference)
    case reject(faces: [FaceAnchor], from: PersonReference)
    case rejectPhoto(photo: String, from: PersonReference)
    case different(SubjectReference, SubjectReference)
    /// `faces` are not the person the rest of their group is, `others` the group's faces that stay: recorded as
    /// different people, and `faces` leave whatever side they shared with `others` in an earlier decision.
    case leaveGroup(faces: [FaceAnchor], others: [FaceAnchor])
    case ignore(faces: [FaceAnchor])
    /// Takes back the decision with this id, or the latest one that still holds.
    case undo(Int?)
    /// The person goes by `name` from now on.
    case rename(PersonReference, to: String)
}

/// What a command's argument names: `g12` is a group, `f340` a face, anything else a person by name or id.
@frozen @_spi(PoolCLI) public enum PeopleTarget: Sendable, Hashable {
    case group(Int)
    case face(Int64)
    case person(String)

    public init(_ text: String) {
        let digits = text.dropFirst()
        // Digits only: `Int` would also take a sign, and "g+12" is not group 12.
        let isNumber = !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
        if text.hasPrefix("g"), isNumber, let number = Int(digits) {
            self = .group(number)
        } else if text.hasPrefix("f"), isNumber, let number = Int64(digits) {
            self = .face(number)
        } else {
            self = .person(text)
        }
    }
}

/// What the people record and its stores refuse or fail with.
public enum PeopleError: Error, Sendable, Hashable {
    /// The name already belongs to someone; merging says the faces are them too.
    case nameTaken(String)
    /// A rename to a name someone else has: that name, and what the renamed person goes by now.
    case nameInUse(String, renaming: String)
    /// Another writer saved first; nothing was written.
    case changed
    case nothingToUndo
    case unknownPerson(String, known: [String])
    /// A change the record cannot take, as a sentence.
    case invalid(String)
    case storeUnreadable(String)
    case unwritable(String)
    /// Another process holds the record's lock and has not let go; nothing was written, and a later save can work.
    case locked(String)
}

/// Everything the person said about people, as plain values: the people they named and their
/// decisions in order. Who is in which photo is worked out from this and the index's groups each
/// time (`People`), so it is never stored twice and never goes stale.
@_spi(PoolCLI) public struct PeopleRecord: Sendable, Hashable, Codable {
    public static let currentFormat = "pool-people/1"

    public var format = PeopleRecord.currentFormat
    /// Goes up by one with every save; a save names the revision it replaces.
    public var revision = 0
    public var people: [Person] = []
    public var decisions: [PeopleDecision] = []
    var nextPerson = 1
    var nextDecision = 1

    public init() { }

    /// The decisions that still hold, in order: none that was undone, and no undo itself.
    public var effective: [PeopleDecision] {
        var undone = Set<Int>()
        for decision in decisions {
            if case .undo(let id) = decision.kind { undone.insert(id) }
        }
        return decisions.filter { decision in
            if case .undo = decision.kind { return false }
            return !undone.contains(decision.id)
        }
    }

    /// What makes the record contradict itself, if anything does. Every write keeps these true, so
    /// one that fails was edited by hand or cut short: an id used twice would let one undo take two
    /// decisions back, and a circle of merges would make one person several.
    public var inconsistency: String? {
        var seen = Set<Int>()
        for decision in decisions where !seen.insert(decision.id).inserted { return "decision \(decision.id) is there twice" }
        if let last = seen.max(), nextDecision <= last { return "the next decision would be \(nextDecision), which decision \(last) is past" }
        var ids = Set<String>()
        for person in people {
            guard ids.insert(person.id).inserted else { return "person \(person.id) is there twice" }
            if person.id.hasPrefix("p"), let number = Int(person.id.dropFirst()), number >= nextPerson {
                return "the next person would be p\(nextPerson), which \(person.id) is past"
            }
        }
        var earlier = [Int: PeopleDecision]()
        for decision in decisions {
            if case .undo(let id) = decision.kind {
                guard let target = earlier[id] else { return "decision \(decision.id) takes back decision \(id), which does not come before it" }
                if case .undo = target.kind { return "decision \(decision.id) takes back an undo" }
            }
            earlier[decision.id] = decision
        }
        var merges = [String: String]()
        for decision in effective {
            let named: [String]
            switch decision.kind {
            case .assign(let person, _), .reject(let person, _), .rejectPhoto(let person, _), .rename(let person, _, _): named = [person]
            case .merge(let from, let into):
                named = [from, into]
                merges[from] = into
            case .different(let one, let other):
                named = [one, other].compactMap { subject in if case .person(let id) = subject { id } else { nil } }
            case .ignore, .undo: named = []
            }
            if let missing = named.first(where: { !ids.contains($0) }) { return "decision \(decision.id) is about \(missing), who is not in the file" }
        }
        for start in merges.keys {
            var id = start, steps = 0
            while let next = merges[id] {
                id = next
                steps += 1
                if id == start || steps > merges.count { return "the merges of \(start) go round in a circle" }
            }
        }
        return nil
    }

    /// The person `id` goes by now, after every merge that still holds.
    public func canonical(_ id: String) -> String {
        resolved.canonical(id)
    }

    public func person(_ id: String) -> Person? {
        let id = canonical(id)
        return people.first { $0.id == id }
    }

    /// The person going by `name`, any case; a person merged into another no longer goes by a name.
    public func person(named name: String) -> Person? {
        resolved.person(named: name)
    }

    /// The record worked out once, for a caller that asks it about many people or decisions.
    package var resolved: Resolved { Resolved(self) }

    /// The decisions that still hold, who each person goes by after the merges, and who goes by each name.
    package struct Resolved: Sendable {
        package let effective: [PeopleDecision]
        private let merges: [String: String]
        private var byName: [String: Person]

        init(_ record: PeopleRecord) {
            effective = record.effective
            var merges = [String: String]()
            for decision in effective {
                if case .merge(let from, let into) = decision.kind { merges[from] = into }
            }
            self.merges = merges
            byName = [:]
            for person in record.people where canonical(person.id) == person.id {
                byName[PeopleRecord.key(person.name)] = byName[PeopleRecord.key(person.name)] ?? person
            }
        }

        package func canonical(_ id: String) -> String {
            var id = id, seen = Set<String>()
            while let next = merges[id], seen.insert(id).inserted { id = next }
            return id
        }

        package func person(named name: String) -> Person? {
            byName[PeopleRecord.key(name)]
        }
    }

    public static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).nameKey
    }

    public struct Applied: Sendable, Hashable {
        public var decision: PeopleDecision
        /// The person the change was about, by the name they go by now.
        public var person: Person?
        /// The decision an undo took back.
        public var undone: PeopleDecision?
        /// The people an undo removed: those nothing that still holds speaks of.
        public var removed: [Person] = []
    }

    /// The only way the record changes: checks `change` against what it holds, then appends.
    /// `imported` are the people sources name, so a name already in use there is seen too.
    @discardableResult
    public mutating func apply(_ change: PeopleChange, imported: [ImportedPerson] = [], now: Date = Date()) throws(PeopleError) -> Applied {
        func requireFaces(_ faces: [FaceAnchor]) throws(PeopleError) {
            guard !faces.isEmpty else { throw .invalid("There are no faces to act on.") }
        }
        var person: Person?, undone: PeopleDecision?, removed = [Person](), leaves: Bool?
        let kind: PeopleDecision.Kind
        switch change {
        case .name(let faces, let name, let merge):
            try requireFaces(faces)
            let name = try Self.cleaned(name)
            let named: Person
            if let existing = self.person(named: name) {
                guard merge else { throw .nameTaken(existing.name) }
                named = existing
            } else if let known = imported.first(where: { Self.key($0.name) == Self.key(name) || ($0.isOwner && Self.key(name) == "me") }) {
                guard merge else { throw .nameTaken(known.name) }
                named = adopt(known)
            } else {
                named = Person(id: "p\(nextPerson)", name: name)
                nextPerson += 1
                people.append(named)
            }
            person = named
            kind = .assign(person: named.id, faces: faces)
        case .assign(let faces, let reference):
            try requireFaces(faces)
            let to = try resolve(reference)
            person = to
            kind = .assign(person: to.id, faces: faces)
        case .merge(let from, let into):
            let target = try resolve(into), source = try resolve(from)
            guard source.id != target.id else { throw .invalid("\(target.name) is already that person.") }
            person = target
            kind = .merge(from: source.id, into: target.id)
        case .reject(let faces, let reference):
            try requireFaces(faces)
            let from = try resolve(reference)
            person = from
            kind = .reject(person: from.id, faces: faces)
        case .rejectPhoto(let photo, let reference):
            let from = try resolve(reference)
            person = from
            kind = .rejectPhoto(person: from.id, photo: photo)
        case .different(let one, let other):
            var sides = [PeopleSubject]()
            for side in [one, other] {
                switch side {
                case .faces(let faces):
                    try requireFaces(faces)
                    sides.append(.faces(faces))
                case .person(let reference):
                    sides.append(.person(try resolve(reference).id))
                }
            }
            guard sides[0] != sides[1] else { throw .invalid("Both sides are the same person.") }
            kind = .different(sides[0], sides[1])
        case .leaveGroup(let faces, let others):
            try requireFaces(faces)
            try requireFaces(others)
            guard Set(faces).isDisjoint(with: others) else { throw .invalid("A face cannot leave a group it stays in.") }
            kind = .different(.faces(faces), .faces(others))
            leaves = true
        case .ignore(let faces):
            try requireFaces(faces)
            kind = .ignore(faces: faces)
        case .rename(let reference, let name):
            let name = try Self.cleaned(name)
            var renamed = try resolve(reference)
            // Not `people.name_taken`, whose way out is --merge: joining two people is `merge`, never a rename.
            let other = self.person(named: name).flatMap { $0.id == renamed.id ? nil : $0.name }
                ?? imported.first { $0.key != renamed.imported && (Self.key($0.name) == Self.key(name) || ($0.isOwner && Self.key(name) == "me")) }?.name
            if let other { throw .nameInUse(other, renaming: renamed.name) }
            guard renamed.name != name else { throw .invalid("\(name) is their name already.") }
            kind = .rename(person: renamed.id, from: renamed.name, to: name)
            renamed.name = name
            people = people.map { $0.id == renamed.id ? renamed : $0 }
            person = renamed
        case .undo(let id):
            guard let target = id.map({ id in effective.first { $0.id == id } }) ?? effective.last else { throw .nothingToUndo }
            undone = target
            kind = .undo(target.id)
            // A person exists through what was said about them: one nothing speaks of any more goes too.
            let remaining = effective.filter { $0.id != target.id }
            removed = people.filter { person in !remaining.contains { $0.mentions(person.id) } }
            people.removeAll { person in removed.contains { $0.id == person.id } }
            if case .rename(let id, let from, _) = target.kind {
                // The name the renames that still hold leave: the latest of them, or the one before the first.
                let renames = decisions.compactMap { decision -> (id: Int, from: String, to: String)? in
                    guard case .rename(id, let from, let to) = decision.kind else { return nil }
                    return (decision.id, from, to)
                }
                let holding = renames.filter { rename in remaining.contains { $0.id == rename.id } }
                let name = holding.last?.to ?? renames.first?.from ?? from
                people = people.map { person in
                    var person = person
                    if person.id == id { person.name = name }
                    return person
                }
            }
        }
        let decision = PeopleDecision(id: nextDecision, date: now, kind: kind, leaves: leaves)
        nextDecision += 1
        decisions.append(decision)
        return Applied(decision: decision, person: person, undone: undone, removed: removed)
    }

    /// The record's person for a source's person, made on first meeting.
    private mutating func adopt(_ known: ImportedPerson) -> Person {
        if let existing = people.first(where: { $0.imported == known.key }).flatMap({ person($0.id) }) { return existing }
        // A source's name is someone else's text: kept only in the shape a typed name may have.
        let created = Person(id: "p\(nextPerson)", name: (try? Self.cleaned(known.name)) ?? known.key, imported: known.key)
        nextPerson += 1
        people.append(created)
        return created
    }

    private mutating func resolve(_ reference: PersonReference) throws(PeopleError) -> Person {
        switch reference {
        case .known(let id):
            guard let person = person(id) else { throw .unknownPerson(id, known: people.map(\.name)) }
            return person
        case .imported(let known):
            return adopt(known)
        }
    }

    /// A name as it is kept: trimmed, one line, nothing a terminal would act on. A name may not look
    /// like an option (`-x`) or like a group or face (`g12`, `f340`): commands take all three in one place.
    static func cleaned(_ name: String) throws(PeopleError) -> String {
        let name = name.terminalSafe.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120 else { throw .invalid("A name is 1 to 120 characters.") }
        guard !name.hasPrefix("-"), case .person = PeopleTarget(name) else {
            throw .invalid("A name cannot start with a dash or read like a group or face id (g12, f340).")
        }
        return name
    }
}

@_spi(PoolCLI) extension PeopleDecision {
    func mentions(_ person: String) -> Bool {
        switch kind {
        case .assign(let id, _), .reject(let id, _), .rejectPhoto(let id, _), .rename(let id, _, _): id == person
        case .merge(let from, let into): from == person || into == person
        case .different(let one, let other): [one, other].contains(.person(person))
        case .ignore, .undo: false
        }
    }
}

/// Where what the person said about people is kept. Each client brings its own: a file for the
/// CLI, an app's own database or its sync for an app. Faces, vectors and groups are not its
/// business: they are made from the photos and live in the index.
@_spi(PoolCLI) public protocol PeopleStore: Sendable {
    /// The record as it is now; an empty one when nothing was saved yet.
    func load() throws(PeopleError) -> PeopleRecord

    /// Saves `record` in place of the one at `revision`. When the stored record is at another
    /// revision someone else saved in between: throws `PeopleError.changed` and stores nothing, so
    /// two writers can never lose a decision. `apply` starts over on exactly that case, unless its
    /// caller named the revision it expects, which then gets the error back.
    /// `record.revision` must be past `revision`, and a store does not check it: `apply` advances it,
    /// so callers go through `apply`. A save at the same revision would let a stale writer's save through.
    func save(_ record: PeopleRecord, replacing revision: Int) throws(PeopleError)
}

@_spi(PoolCLI) extension PeopleStore {
    /// One save of everything `changes` takes down on the newest record: when any of it is refused,
    /// none is written, and when another writer got in between it starts over. With `revision`, the
    /// record must still be at that revision (what a surface showed the person): otherwise it is
    /// `people.changed` at once, since what they answered may no longer be what is there.
    @discardableResult
    public func apply(
        expecting revision: Int? = nil, _ changes: (inout PeopleRecord) throws(PeopleError) -> [PeopleRecord.Applied],
    ) throws(PeopleError) -> (record: PeopleRecord, applied: [PeopleRecord.Applied]) {
        var conflict = PeopleError.changed
        // Each lost round means another writer got a decision in, so a few rounds cover any real use.
        for _ in 0..<16 {
            var record = try load()
            let known = record.revision
            if let revision, known != revision { throw .changed }
            let applied = try changes(&record)
            guard !applied.isEmpty else { return (record, []) }
            record.revision = known + 1
            do throws(PeopleError) {
                try save(record, replacing: known)
                return (record, applied)
            } catch {
                guard error == .changed, revision == nil else { throw error }
                conflict = error
            }
        }
        throw conflict
    }

    @discardableResult
    public func apply(
        _ changes: [PeopleChange], imported: [ImportedPerson] = [], expecting revision: Int? = nil,
    ) throws(PeopleError) -> (record: PeopleRecord, applied: [PeopleRecord.Applied]) {
        try apply(expecting: revision) { record throws(PeopleError) in
            var applied = [PeopleRecord.Applied]()
            for change in changes { applied.append(try record.apply(change, imported: imported)) }
            return applied
        }
    }

    @discardableResult
    public func apply(_ change: PeopleChange, imported: [ImportedPerson] = []) throws(PeopleError) -> (record: PeopleRecord, applied: PeopleRecord.Applied) {
        let result = try apply([change], imported: imported)
        return (result.record, result.applied[0])
    }
}

/// The forms a name is kept and compared in, for hosts that show or match names the way the record does.
@_spi(PoolCLI) public enum PeopleNames: Sendable {
    /// `text` safe to print on a terminal, as `PeopleRecord` keeps a name.
    public static func terminalSafe(_ text: String) -> String { text.terminalSafe }

    /// `name` in the form names are compared in; `PeopleRecord.key` also trims it first.
    public static func key(_ name: String) -> String { name.nameKey }
}

extension String {
    /// Text from files and the library (area names, captions, paths, names) made safe to print on a
    /// terminal: control codes, direction overrides, invisible marks and tag characters are dropped.
    /// The two joiners (U+200C, U+200D) stay: they hold a joined emoji together and are part of the
    /// spelling in Persian and several Indic scripts, and a terminal does nothing with them. A name
    /// is kept, looked up and shown in this one form. JSON stays exact.
    var terminalSafe: String {
        String(String.UnicodeScalarView(unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x00...0x1F, 0x7F...0x9F, 0x200B, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF, 0xE0000...0xE007F: false
            default: true
            }
        }))
    }

    /// The form an album's or a person's name is compared in: lower case with composed letters, so
    /// `é` typed as one character and as `e` with an accent are one name. SQLite compares bytes.
    var nameKey: String { lowercased().precomposedStringWithCanonicalMapping }
}
