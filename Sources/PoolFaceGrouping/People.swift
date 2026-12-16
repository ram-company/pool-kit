internal import CryptoKit
internal import Accelerate
import Foundation
@_spi(PoolCLI) public import PoolFaces
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) public import PoolPeople
@_spi(PoolCLI) public import PoolSearch
public import PoolSources

/// Who is in which photo, right now. Worked out each time from three things and stored nowhere:
/// the index's groups of faces, what the person said (`PeopleRecord`), and the people a source
/// already names (Photos). What the person said always wins over the other two.
public struct People: Sendable {
    public struct PersonView: Sendable, Hashable, Codable, Identifiable {
        public enum Origin: String, Sendable, Hashable, Codable {
            /// Named with `pool people name`.
            case pool
            /// Named in Photos only.
            case photos
            /// Named in Photos, and joined with faces or decisions of the person's own.
            case both
        }

        /// The record's id (`p3`), or `a` and the start of the source's id for someone only Photos names.
        public var id: String
        public var name: String
        public var isOwner: Bool
        public var origin: Origin
        public var hidden: Bool
        /// The source's own id for someone only the source names: what a decision about them is filed under.
        public var imported: String?
        /// Rows of the faces that are this person.
        public var faces: [Int64]
        /// Rows of the photos this person is in.
        public var photoRows: [Int64]
        public var groups: [Int]
    }

    public struct GroupView: Sendable, Hashable, Codable, Identifiable {
        public var id: Int
        public var faces: [Int64]
        public var photoCount: Int
        /// The person the group belongs to, when it has one.
        public var person: String?
        /// True when the name comes from Photos and the person has not confirmed it.
        public var suggested: Bool
        public var ignored: Bool
        /// True when the group holds faces of two people the person told apart since it was made
        /// (a merge taken back, say). It names nobody until the faces are grouped again.
        public var mixed = false
    }

    public var people: [PersonView]
    /// Every group, largest first.
    public var groups: [GroupView]
    public var facePerson: [Int64: String]
    /// For each group an ignore points at, the decisions that do: what `unignore` takes back.
    public var ignoredBy: [Int: [Int]]
    /// The faces by row, as the index holds them.
    public var faces: [Int64: FaceRecord]

    /// By id, by name in any case, or `me` for the owner.
    public func person(matching text: String) -> PersonView? {
        let key = PeopleRecord.key(text)
        return people.first { $0.id == text } ?? people.first { PeopleRecord.key($0.name) == key } ?? (key == "me" ? people.first(where: \.isOwner) : nil)
    }

    public func group(_ id: Int) -> GroupView? { groups.first { $0.id == id } }

    /// The people sources name, for checking a new name against.
    @_spi(PoolCLI) public var imported: [ImportedPerson]

    /// What the index holds about people, as plain values.
    public struct Evidence: Sendable {
        public var faces: [FaceRecord]
        public var groups: [Int64: Int]
        public var namedFaces: [(photoRow: Int64, face: NamedFace)]
        /// People a source names with the rows of their photos, for sources that give no face boxes.
        public var namedPeople: [(id: String, name: String, isOwner: Bool, photoRows: [Int64])]
        /// Rows of the photos decisions mention by id.
        public var photoRows: [String: Int64]

        public init(
            faces: [FaceRecord] = [], groups: [Int64: Int] = [:], namedFaces: [(photoRow: Int64, face: NamedFace)] = [],
            namedPeople: [(id: String, name: String, isOwner: Bool, photoRows: [Int64])] = [], photoRows: [String: Int64] = [:],
        ) {
            self.faces = faces
            self.groups = groups
            self.namedFaces = namedFaces
            self.namedPeople = namedPeople
            self.photoRows = photoRows
        }
    }

    /// Finds faces again by anchor: the face of that photo covering most of the anchor's box. All
    /// the anchors of one photo are matched together, best fit first and one face each: matched one
    /// by one, two people's anchors that sat side by side could both land on the same face after the
    /// photo was read again, and one person's word would overwrite the other's. An anchor whose
    /// face went to a better fit takes its next face or none; two that fit one face equally well
    /// both go without it.
    public struct Anchors: Sendable {
        private var resolved = [FaceAnchor: Int64]()

        @_spi(PoolCLI) public init(_ faces: [FaceRecord], resolving anchors: some Sequence<FaceAnchor>) {
            var byPhoto = [String: [FaceRecord]](), wanted = [String: Set<FaceAnchor>]()
            for face in faces { byPhoto[face.photo, default: []].append(face) }
            for anchor in anchors { wanted[anchor.photo, default: []].insert(anchor) }
            for (photo, anchors) in wanted {
                var fits = [(overlap: Double, anchor: FaceAnchor, face: Int64)]()
                for anchor in anchors {
                    for face in byPhoto[photo] ?? [] {
                        let overlap = face.box.overlap(anchor.box)
                        if overlap >= FaceAnchor.minimumOverlap { fits.append((overlap, anchor, face.id)) }
                    }
                }
                fits.sort { ($1.overlap, $0.face, $0.anchor.box.x, $0.anchor.box.y) < ($0.overlap, $1.face, $1.anchor.box.x, $1.anchor.box.y) }
                var taken = Set<Int64>()
                for (index, fit) in fits.enumerated() where resolved[fit.anchor] == nil && !taken.contains(fit.face) {
                    taken.insert(fit.face)
                    let contested = fits[(index + 1)...].contains { $0.face == fit.face && abs($0.overlap - fit.overlap) < 1e-9 && $0.anchor != fit.anchor && resolved[$0.anchor] == nil }
                    if !contested { resolved[fit.anchor] = fit.face }
                }
            }
        }

        @_spi(PoolCLI) public func face(at anchor: FaceAnchor) -> Int64? { resolved[anchor] }

        @_spi(PoolCLI) public func faces(at anchors: [FaceAnchor]) -> [Int64] { anchors.compactMap(face) }
    }

    @_spi(PoolCLI) public init(evidence: Evidence, record: PeopleRecord) {
        let resolved = record.resolved
        let anchors = Anchors(evidence.faces, resolving: PeopleRecord.anchors(of: resolved.effective))
        let byID = Dictionary(evidence.faces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // What the person said, in order: a later word on the same face replaces an earlier one.
        var explicit = [Int64: String](), rejected = Set<[String]>(), rejectedPhotos = Set<[String]>(), ignores = [(decision: Int, faces: [Int64])]()
        // Faces the person said are not a given person, as "these and that person are different people".
        var apart = [(faces: [Int64], person: String)]()
        for decision in resolved.effective {
            switch decision.kind {
            case .assign(let person, let faces):
                let person = resolved.canonical(person)
                for face in anchors.faces(at: faces) {
                    explicit[face] = person
                    rejected.remove(["\(face)", person])
                }
            case .reject(let person, let faces):
                let person = resolved.canonical(person)
                for face in anchors.faces(at: faces) {
                    if explicit[face] == person { explicit[face] = nil }
                    rejected.insert(["\(face)", person])
                }
            case .rejectPhoto(let person, let photo):
                rejectedPhotos.insert([photo, resolved.canonical(person)])
            case .ignore(let faces):
                ignores.append((decision.id, anchors.faces(at: faces)))
            case .different(.faces(let faces), .person(let person)), .different(.person(let person), .faces(let faces)):
                apart.append((anchors.faces(at: faces), resolved.canonical(person)))
            case .merge, .different, .undo, .rename:
                break
            }
        }

        var members = [Int: [Int64]]()
        for (face, group) in evidence.groups where byID[face] != nil { members[group, default: []].append(face) }

        // A group belongs to the person most of its named faces are. One stray named face does not
        // name a group; it stays that person on its own.
        // Two people with a real share of one group cannot both be it. Grouping never makes such a
        // group, so it is one made before the person told the two apart (a merge taken back): it
        // names nobody, least of all on an equal vote, until the faces are grouped again.
        var groupPerson = [Int: String](), mixed = Set<Int>()
        for (group, faces) in members {
            var votes = [String: Int]()
            for face in faces { if let person = explicit[face] { votes[person, default: 0] += 1 } }
            let ranked = votes.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            guard let winner = ranked.first, winner.value >= 2 else { continue }
            if ranked.count > 1, ranked[1].value >= 2 {
                mixed.insert(group)
            } else {
                groupPerson[group] = winner.key
            }
        }

        // An ignored group is the one holding most of the faces an ignore named. Naming it lifts the
        // ignore; a name Photos suggests does not: the person's word beats the suggestion.
        var ignoredBy = [Int: [Int]]()
        for ignore in ignores {
            var votes = [Int: Int]()
            for face in ignore.faces { if let group = evidence.groups[face] { votes[group, default: 0] += 1 } }
            let winner = votes.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })
            // Also every group made only of faces the ignore named: a new model may split the ignored
            // group down the middle, and neither half may come back as someone to name.
            for (group, count) in votes where (group == winner?.key && count * 2 > ignore.faces.count) || count == members[group]?.count {
                ignoredBy[group, default: []].append(ignore.decision)
            }
        }
        for group in groupPerson.keys { ignoredBy[group] = nil }

        // "These faces are not that person" holds for the faces and for the group most of them are in.
        var apartFaces = [Int64: Set<String>](), apartGroups = [Int: Set<String>]()
        for entry in apart {
            var votes = [Int: Int]()
            for face in entry.faces {
                apartFaces[face, default: []].insert(entry.person)
                if let group = evidence.groups[face] { votes[group, default: 0] += 1 }
            }
            if let winner = votes.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), winner.value * 2 > entry.faces.count {
                apartGroups[winner.key, default: []].insert(entry.person)
            }
        }

        // A source's people: each is the record's person of the same source id or the same name, or their own.
        var viewOf = [String: String](), sourceNames = [String: (name: String, isOwner: Bool)]()
        var known = [ImportedPerson]()
        func noteSourcePerson(_ key: String, name: String, isOwner: Bool) {
            guard viewOf[key] == nil else { return }
            sourceNames[key] = (name, isOwner)
            known.append(ImportedPerson(key: key, name: name, isOwner: isOwner))
            if let joined = record.people.first(where: { $0.imported == key }) {
                viewOf[key] = resolved.canonical(joined.id)
            } else if let same = resolved.person(named: name), same.imported == nil {
                // Only someone the person named themselves takes a source's person of that name in: one
                // adopted from the source is that one source person, and a namesake stays apart.
                viewOf[key] = same.id
            } else {
                viewOf[key] = "a" + key.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(8)
            }
        }
        for person in evidence.namedPeople { noteSourcePerson(person.id, name: person.name, isOwner: person.isOwner) }
        for entry in evidence.namedFaces { noteSourcePerson(entry.face.person, name: entry.face.name, isOwner: entry.face.isOwner) }

        var facesByPhotoRow = [Int64: [FaceRecord]]()
        for face in evidence.faces { facesByPhotoRow[face.photoRow, default: []].append(face) }
        var suggested = [Int64: String]()
        var sourcePhotos = [String: Set<Int64>](), boxedPhotos = [String: Set<Int64>]()
        var unmatched = [(view: String, photoRow: Int64)]()
        for (photoRow, namedFace) in evidence.namedFaces {
            guard let view = viewOf[namedFace.person] else { continue }
            boxedPhotos[namedFace.person, default: []].insert(photoRow)
            guard let match = Self.match(namedFace, among: facesByPhotoRow[photoRow] ?? []) else {
                unmatched.append((view, photoRow))
                continue
            }
            // What the person ruled out is no suggestion, for the face or as a vote for its group:
            // "not this person" on the faces a name came from must take the name off the rest too.
            let ruledOut = rejected.contains(["\(match.id)", view]) || rejectedPhotos.contains([match.photo, view])
                || apartFaces[match.id]?.contains(view) == true
                || evidence.groups[match.id].map { apartGroups[$0]?.contains(view) == true } == true
            if !ruledOut { suggested[match.id] = view }
        }
        // Photos a source lists for a person without saying where the face is.
        for person in evidence.namedPeople {
            guard let view = viewOf[person.id] else { continue }
            sourcePhotos[view, default: []].formUnion(Set(person.photoRows).subtracting(boxedPhotos[person.id] ?? []))
        }
        for entry in unmatched { sourcePhotos[entry.view, default: []].insert(entry.photoRow) }

        // A group nobody named takes a source's name when enough of its faces carry it and most that carry any agree.
        var groupSuggestion = [Int: String]()
        for (group, faces) in members where groupPerson[group] == nil && ignoredBy[group] == nil && !mixed.contains(group) {
            var votes = [String: Int]()
            for face in faces { if let view = suggested[face] { votes[view, default: 0] += 1 } }
            let labelled = votes.values.reduce(0, +)
            let ranked = votes.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            // Never on an equal vote: which of two names won would be down to their spelling.
            guard let winner = ranked.first, winner.value >= min(3, faces.count), winner.value * 2 >= labelled,
                  ranked.count < 2 || ranked[1].value < winner.value else { continue }
            groupSuggestion[group] = winner.key
        }

        var facePerson = [Int64: String]()
        for face in evidence.faces {
            let group = evidence.groups[face.id]
            let isIgnored = group.map { ignoredBy[$0] != nil } ?? false
            let candidates = [group.flatMap { groupPerson[$0] }, group.flatMap { groupSuggestion[$0] }, isIgnored ? nil : suggested[face.id]]
            // The person's own word on a face is final; below it, the first source that is not ruled out.
            if let said = explicit[face.id] {
                facePerson[face.id] = said
            } else if let person = candidates.compactMap(\.self).first(where: { !rejected.contains(["\(face.id)", $0]) }) {
                facePerson[face.id] = person
            }
        }

        var facesOf = [String: [Int64]](), photosOf = [String: Set<Int64>](), groupsOf = [String: Set<Int>]()
        for (face, person) in facePerson.sorted(by: { $0.key < $1.key }) {
            guard let record = byID[face], !rejectedPhotos.contains([record.photo, person]) else { continue }
            facesOf[person, default: []].append(face)
            photosOf[person, default: []].insert(record.photoRow)
            if let group = evidence.groups[face] { groupsOf[person, default: []].insert(group) }
        }
        let rejectedRows = Set(rejectedPhotos.compactMap { pair in evidence.photoRows[pair[0]].map { ["\($0)", pair[1]] } })
        for (view, rows) in sourcePhotos {
            photosOf[view, default: []].formUnion(rows.filter { !rejectedRows.contains(["\($0)", view]) })
        }

        var views = [PersonView]()
        var linked = Set<String>()
        for key in viewOf.keys.sorted() { linked.insert(viewOf[key]!) }
        for person in record.people where resolved.canonical(person.id) == person.id {
            let owner = sourceNames.contains { viewOf[$0.key] == person.id && $0.value.isOwner }
            views.append(PersonView(
                id: person.id, name: person.name, isOwner: owner, origin: linked.contains(person.id) ? .both : .pool, hidden: person.hidden, imported: nil,
                faces: facesOf[person.id] ?? [], photoRows: (photosOf[person.id] ?? []).sorted(), groups: (groupsOf[person.id] ?? []).sorted()))
        }
        for key in viewOf.keys.sorted() {
            guard let view = viewOf[key], !views.contains(where: { $0.id == view }), let source = sourceNames[key] else { continue }
            views.append(PersonView(
                id: view, name: source.name, isOwner: source.isOwner, origin: .photos, hidden: false, imported: key,
                faces: facesOf[view] ?? [], photoRows: (photosOf[view] ?? []).sorted(), groups: (groupsOf[view] ?? []).sorted()))
        }
        people = views.sorted { ($1.photoRows.count, $0.name, $0.id) < ($0.photoRows.count, $1.name, $1.id) }

        groups = members.map { group, faces in
            let person = groupPerson[group] ?? groupSuggestion[group]
            return GroupView(
                id: group, faces: faces.sorted(), photoCount: Set(faces.compactMap { byID[$0]?.photoRow }).count, person: person,
                suggested: groupPerson[group] == nil && person != nil, ignored: ignoredBy[group] != nil, mixed: mixed.contains(group))
        }.sorted { ($1.faces.count, $0.id) < ($0.faces.count, $1.id) }
        self.facePerson = facePerson
        self.ignoredBy = ignoredBy
        faces = byID
        imported = known
    }

    /// The face of ours a source's named face is: its centre is inside our box, and the smallest such box wins.
    public static func match(_ named: NamedFace, among faces: [FaceRecord]) -> FaceRecord? {
        let centre = named.uprightCentre
        return faces.filter { $0.box.contains(x: centre.x, y: centre.y) }.min { $0.box.width * $0.box.height < $1.box.width * $1.box.height }
    }

    /// The labels grouping must keep apart, from what the person said.
    @_spi(PoolCLI) public static func constraints(record: PeopleRecord, faces: [FaceRecord]) -> FaceGrouping.Constraints {
        let resolved = record.resolved
        let anchors = Anchors(faces, resolving: PeopleRecord.anchors(of: resolved.effective))
        var constraints = FaceGrouping.Constraints()
        constraints.people = Set(record.people.map(\.id))
        for decision in resolved.effective {
            switch decision.kind {
            case .assign(let person, let faces):
                // A face is one person at a time: a later name replaces an earlier one and leaves other labels be.
                for face in anchors.faces(at: faces) {
                    constraints.labels[face, default: []].subtract(constraints.people)
                    constraints.labels[face, default: []].insert(resolved.canonical(person))
                }
            case .different(let one, let other):
                // Faces taken out of a group leave the sides they shared with the faces that stay: the later word
                // about them replaces the earlier, as a later name does. A plain "different" takes nothing back.
                if decision.leaves == true, case .faces(let leaving) = one, case .faces(let staying) = other {
                    let shared = Set(anchors.faces(at: staying).flatMap { constraints.labels[$0] ?? [] }).subtracting(constraints.people)
                    for face in anchors.faces(at: leaving) { constraints.labels[face]?.subtract(shared) }
                    constraints.leaving.insert("different \(decision.id).0")
                }
                let labels = [one, other].enumerated().map { side, subject -> String in
                    switch subject {
                    case .person(let id): return resolved.canonical(id)
                    case .faces(let faces):
                        let label = "different \(decision.id).\(side)"
                        for face in anchors.faces(at: faces) { constraints.labels[face, default: []].insert(label) }
                        return label
                    }
                }
                constraints.different.insert(labels.sorted())
            case .reject, .rejectPhoto, .merge, .ignore, .undo, .rename:
                break
            }
        }
        return constraints
    }
}

extension People {
    /// What `index` and `record` say now. `sources` are the models grouping may read, best first.
    @_spi(PoolCLI) public static func current<Index: PeopleIndex>(index: Index, record: PeopleRecord, sources: [String]) throws(Index.Failure) -> People {
        People(evidence: try evidence(index: index, record: record, sources: sources), record: record)
    }

    @_spi(PoolCLI) public static func evidence<Index: PeopleIndex>(index: Index, record: PeopleRecord, sources: [String]) throws(Index.Failure) -> Evidence {
        let source = try index.groupingSource(known: sources, preferring: nil)
        var mentioned = [String]()
        for decision in record.effective {
            if case .rejectPhoto(_, let photo) = decision.kind { mentioned.append(photo) }
        }
        return Evidence(
            faces: try index.faces(source: source?.source, revision: source?.revision), groups: try index.faceGroups(),
            namedFaces: try index.namedFaces(), namedPeople: try index.namedPeople(), photoRows: try index.photoRows(ids: mentioned))
    }

    public struct GroupingSummary: Sendable, Hashable, Codable {
        public var source: String?
        public var faces: Int
        /// Faces good enough to group.
        public var eligible: Int
        public var grouped: Int
        public var groups: Int
        public var duration: Duration

        init(source: String?, faces: Int, eligible: Int, grouped: Int, groups: Int, duration: Duration) {
            self.source = source
            self.faces = faces
            self.eligible = eligible
            self.grouped = grouped
            self.groups = groups
            self.duration = duration
        }

        private enum CodingKeys: String, CodingKey {
            case source, faces, eligible, grouped, groups
            case duration = "seconds"
        }
    }

    /// Groups the index's faces again and stores the result, through the grouper `makeGrouper` makes for
    /// the model and revision whose vectors are grouped. Group numbers carry over where most of a group's faces stay
    /// together, and what the person said is read as constraints. `source` and `revision` are the model a
    /// pass just read faces with (`groupingSource` says when its vectors take over). When the faces, the
    /// model, the grouper and what the person said are all what the stored grouping was made from, nothing
    /// is grouped again: a watching pass with nothing new costs a few queries, not every face against every
    /// face. A maker that answers nil has nothing that may group those vectors now, and the stored groups stay
    /// as they are. `gate` only counts the faces good enough to group.
    @discardableResult
    @_spi(PoolCLI) public static func regroup<Index: PeopleIndex>(
        index: Index, record: PeopleRecord, sources: [String], source preferred: String? = nil, revision: String? = nil,
        counting gate: FaceGate = FaceGate(), grouper makeGrouper: (_ source: String, _ revision: String) throws(FaceModelError) -> (any FaceGrouper)?,
    ) throws(GroupingError<Index.Failure>) -> GroupingSummary {
        func stored<Value>(_ read: () throws(Index.Failure) -> Value) throws(GroupingError<Index.Failure>) -> Value {
            do { return try read() } catch { throw .index(error) }
        }
        func grouping<Value>(_ work: () throws(FaceModelError) -> Value) throws(GroupingError<Index.Failure>) -> Value {
            do { return try work() } catch { throw .grouper(error) }
        }
        let start = ContinuousClock.now
        // A caller that names only the model means that model's vectors as they are.
        var pass: (source: String, revision: String)?
        if let preferred {
            if let revision { pass = (preferred, revision) } else { pass = try stored { () throws(Index.Failure) in try index.faceSource(among: [preferred]) } }
        }
        guard let source = try stored({ () throws(Index.Failure) in try index.groupingSource(known: sources, preferring: pass) }) else {
            return GroupingSummary(source: nil, faces: 0, eligible: 0, grouped: 0, groups: 0, duration: .zero)
        }
        let faces = try stored { () throws(Index.Failure) in try index.faces(source: source.source, revision: source.revision) }
        let eligible = faces.filter(gate.admits).count
        func unchanged() throws(GroupingError<Index.Failure>) -> GroupingSummary {
            let groups = try stored { () throws(Index.Failure) in try index.faceGroups() }
            return GroupingSummary(
                source: source.source, faces: faces.count, eligible: eligible, grouped: groups.count, groups: Set(groups.values).count,
                duration: ContinuousClock.now - start)
        }
        guard let grouper = try grouping({ () throws(FaceModelError) in try makeGrouper(source.source, source.revision) }) else { return try unchanged() }
        let constraints = constraints(record: record, faces: faces)
        let state = try stored { () throws(Index.Failure) in try index.peopleState() }
        let fingerprint = try stored { () throws(Index.Failure) in try index.faceFingerprint(source: source.source, revision: source.revision) }
        let basis = Self.basis([
            source.source, source.revision, fingerprint,
            grouper.signature, constraints.signature,
        ])
        if state["basis"] == basis { return try unchanged() }
        let withVectors = Set(faces.filter(\.hasVector).map(\.id))
        let rows = try stored { () throws(Index.Failure) in
            try index.faceVectorRows(source: source.source, revision: source.revision) { withVectors.contains($0) }
        }
        let byID = Dictionary(faces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var grouped = [FaceRecord](), vectors = [Float]()
        for (row, id) in rows.ids.enumerated() {
            guard let face = byID[id] else { continue }
            grouped.append(face)
            vectors += rows.values[row * rows.dimension..<(row + 1) * rows.dimension]
        }
        let toGroup = FacesToGroup(faces: grouped, dimension: rows.dimension, vectors: vectors)
        let groups = try grouping { () throws(FaceModelError) in try grouper.groups(of: toGroup, respecting: constraints.said) }
        var next = Int(state["nextGroup"] ?? "") ?? 1
        let previous = try stored { () throws(Index.Failure) in try index.faceGroups() }
        let numbers = FaceGrouping.numbered(groups, previous: previous, next: &next)
        var assignment = [Int64: Int]()
        for (group, number) in zip(groups, numbers) {
            for face in group { assignment[face] = number }
        }
        let saved = ["nextGroup": "\(next)", "source": source.source, "revision": source.revision, "basis": basis]
        try stored { () throws(Index.Failure) in try index.saveFaceGroups(assignment, state: saved) }
        return GroupingSummary(
            source: source.source, faces: faces.count, eligible: eligible, grouped: assignment.count, groups: groups.count,
            duration: ContinuousClock.now - start)
    }

    /// One short text for everything a grouping was made from; the same parts give the same text in every run.
    static func basis(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The anchors a decision about a group keeps: its best faces, enough to find the group again
    /// after the index is rebuilt, few enough to stay readable in the file.
    @_spi(PoolCLI) public func exemplars(of faceIDs: [Int64], limit: Int = 24) -> [FaceAnchor] {
        bestShots(of: faceIDs, limit: limit).map(\.anchor)
    }

    /// Faces by how good a picture of the person they are, best first, one per photo while there are others.
    public func bestShots(of faceIDs: [Int64], limit: Int) -> [FaceRecord] {
        let ranked = faceIDs.compactMap { faces[$0] }.sorted { ($1.shotScore, $0.id) < ($0.shotScore, $1.id) }
        var seen = Set<Int64>(), first = [FaceRecord](), rest = [FaceRecord]()
        for face in ranked {
            if seen.insert(face.photoRow).inserted { first.append(face) } else { rest.append(face) }
        }
        return Array((first + rest).prefix(limit))
    }
}

extension People {
    public struct Likeness: Sendable, Hashable, Codable {
        public var person: String
        public var name: String
        /// Cosine similarity of the two centres.
        public var similarity: Double

        public init(person: String, name: String, similarity: Double) {
            self.person = person
            self.name = name
            self.similarity = similarity
        }
    }

    /// For each group without a person, the named person its faces look most like, when close
    /// enough to be worth asking about and not ruled out as different.
    @_spi(PoolCLI) public func likenesses<Index: PeopleIndex>(
        index: Index, record: PeopleRecord, sources: [String], atLeast: Float? = nil,
    ) throws(Index.Failure) -> [Int: Likeness] {
        guard let source = try index.groupingSource(known: sources, preferring: nil) else { return [:] }
        let grouped = Set(groups.flatMap(\.faces))
        let rows = try index.faceVectorRows(source: source.source, revision: source.revision) { grouped.contains($0) }
        let vectors = FaceGrouping.Faces(ids: rows.ids, dimension: rows.dimension, values: rows.values).canonical()
        guard vectors.dimension > 0 else { return [:] }
        let rowOf = Dictionary(uniqueKeysWithValues: vectors.ids.enumerated().map { ($1, $0) })
        func centre(_ faces: [Int64]) -> [Float]? {
            let rows = faces.compactMap { rowOf[$0] }
            return rows.isEmpty ? nil : FaceGrouping.centre(of: rows, in: vectors)
        }
        let threshold = atLeast ?? FaceGrouping.Options.tuned(for: source.source).merge - 0.12
        let constraints = Self.constraints(record: record, faces: Array(faces.values))
        func labels(_ faces: [Int64]) -> Set<String> {
            faces.reduce(into: Set<String>()) { $0.formUnion(constraints.labels[$1] ?? []) }
        }
        // A person carries their own id and whatever their faces were told apart from.
        let named = people.compactMap { person in
            centre(person.faces.filter { grouped.contains($0) }).map { (person, $0, labels(person.faces).union([person.id])) }
        }
        var result = [Int: Likeness]()
        for group in groups where group.person == nil {
            guard let own = centre(group.faces) else { continue }
            let mine = labels(group.faces)
            let best = named.filter { !constraints.conflict(mine, $0.2) }.map { ($0.0, vDSP.dot(own, $0.1)) }.max { $0.1 < $1.1 }
            if let best, best.1 >= threshold {
                result[group.id] = Likeness(person: best.0.id, name: best.0.name, similarity: (Double(best.1) * 1000).rounded() / 1000)
            }
        }
        return result
    }
}

@_spi(PoolCLI) extension PeopleRecord {
    /// Every face the decisions that still hold point at.
    public var anchors: [FaceAnchor] { Self.anchors(of: effective) }

    static func anchors(of effective: [PeopleDecision]) -> [FaceAnchor] {
        effective.flatMap { decision -> [FaceAnchor] in
            switch decision.kind {
            case .assign(_, let faces), .reject(_, let faces), .ignore(let faces): faces
            case .different(let one, let other):
                [one, other].flatMap { subject -> [FaceAnchor] in if case .faces(let faces) = subject { faces } else { [] } }
            case .rejectPhoto, .merge, .undo, .rename: []
            }
        }
    }
}

extension People.PersonView {
    @_spi(PoolCLI) public var photos: PersonPhotos { PersonPhotos(person: PersonRef(id: id, name: name), photoRows: photoRows, faces: faces) }
}
