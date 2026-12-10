internal import Accelerate
import Foundation
internal import PoolFaces

/// Groups face vectors into people. The result depends only on which faces go in, never on their
/// order: faces are sorted by id first, every comparison is exact (no sampling, no index), and ties
/// break by id.
///
/// A face with enough close neighbours is a core face; core faces that are neighbours form a group;
/// a face with too few neighbours joins a group only when every core face near it is in that one
/// group, and otherwise stays out. A group that came out too wide is grouped again more strictly.
/// Last, groups whose centres are close merge, except across two people the person has named or
/// said are different.
public enum FaceGrouping: Sendable {
    public struct Options: Sendable, Hashable, Codable {
        /// Cosine similarity from which two faces are neighbours.
        public var link: Float
        /// A core face has at least this many neighbours, so the smallest group has one more face.
        public var minimumNeighbours: Int
        /// A core face also has at least this share of the neighbours its best-connected neighbour has.
        /// A face between two people has few neighbours next to theirs, so it cannot chain them into one group.
        public var density: Float
        /// Every face of a group must be at least this close to the group's centre.
        public var accept: Float
        /// Cosine similarity of two groups' centres from which they merge.
        public var merge: Float
        /// A face too poor to group on its own merits joins the group whose centre it is at least this close to.
        public var attach: Float
        /// And only when the next group's centre is this much further: a blurred face is about as close to everyone.
        public var attachMargin: Float

        public init(link: Float, minimumNeighbours: Int = 3, density: Float = 0, accept: Float, merge: Float, attach: Float = 2, attachMargin: Float = 0.03) {
            self.link = link
            self.minimumNeighbours = minimumNeighbours
            self.density = density
            self.accept = accept
            self.merge = merge
            self.attach = attach
            self.attachMargin = attachMargin
        }

        /// Tuned on the people already named in one Photos library; `.docs/benchmarks.md` has the scores.
        /// Each model has its own scale: Apple's vectors of two strangers are 0.6 alike, an open model's 0.15.
        /// Centres merge only when nearly the same: below 0.85 Apple's vectors merged different people.
        public static func tuned(for source: String) -> Options {
            switch source {
            case "sface": Options(link: 0.45, density: 0.2, accept: 0.30, merge: 0.90, attach: 0.35)
            case "auraface": Options(link: 0.35, density: 0.2, accept: 0.20, merge: 0.90, attach: 0.25)
            default: Options(link: 0.84, density: 0.2, accept: 0.75, merge: 0.93, attach: 0.80)
            }
        }
    }

    /// What the person said that grouping must respect, as labels on faces.
    public struct Constraints: Sendable, Hashable {
        /// Labels of the faces that carry any: a person's id, or a name for one side of a "different".
        public var labels: [Int64: Set<String>] = [:]
        /// Labels that are people: two different people never share a group.
        public var people: Set<String> = []
        /// Pairs of labels the person said are different people, each pair sorted.
        public var different: Set<[String]> = []
        /// Labels of faces taken out of a group: not a person of their own, only apart from the faces that stay.
        public var leaving: Set<String> = []

        public init() { }

        func conflict(_ one: String, _ other: String) -> Bool {
            guard one != other else { return false }
            return (people.contains(one) && people.contains(other)) || different.contains([one, other].sorted())
        }

        public func conflict(_ one: Set<String>, _ other: Set<String>) -> Bool {
            one.contains { a in other.contains { conflict(a, $0) } }
        }

        /// Everything in here as one text, the same whatever order it was put in.
        /// Separators inside a label are escaped, so the text names one set of labels; a label without
        /// them reads as it always has, which keeps stored digests valid.
        public var signature: String {
            func escaped(_ label: String) -> String {
                guard label.contains(where: { "\\,;|#=".contains($0) }) else { return label }
                return label.reduce(into: "") { text, character in
                    if "\\,;|#=".contains(character) { text.append("\\") }
                    text.append(character)
                }
            }
            let faces = labels.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value.sorted().map(escaped).joined(separator: ","))" }
            let pairs = different.map { $0.map(escaped).joined(separator: "|") }.sorted()
            let parts = [faces.joined(separator: ";"), people.sorted().map(escaped).joined(separator: ","), pairs.joined(separator: ";")]
            // Only when there are any, so the signature of constraints without them reads as before.
            return (leaving.isEmpty ? parts : parts + [leaving.sorted().map(escaped).joined(separator: ",")]).joined(separator: "#")
        }
    }

    /// Unit vectors, one row per face.
    public struct Faces: Sendable {
        public var ids: [Int64]
        public var dimension: Int
        /// `ids.count * dimension` values, row by row.
        public var values: [Float]

        public init(ids: [Int64], dimension: Int, values: [Float]) {
            precondition(values.count == ids.count * dimension, "one row of `dimension` values per face")
            self.ids = ids
            self.dimension = dimension
            self.values = values
        }

        /// The same faces by ascending id, each vector at unit length.
        public func canonical() -> Faces {
            let order = ids.indices.sorted { ids[$0] < ids[$1] }
            var sorted = [Float](repeating: 0, count: values.count)
            for (row, from) in order.enumerated() {
                let vector = FaceVector.normalized(Array(values[from * dimension..<(from + 1) * dimension]))
                sorted.replaceSubrange(row * dimension..<(row + 1) * dimension, with: vector)
            }
            return Faces(ids: order.map { ids[$0] }, dimension: dimension, values: sorted)
        }

        public func row(_ index: Int) -> ArraySlice<Float> { values[index * dimension..<(index + 1) * dimension] }
    }

    /// The groups, each as ascending face ids, ordered by their first face. A face in no group has
    /// too few neighbours to be anyone yet. `weak` are faces that may join a group but never shape
    /// one (small, turned away, poorly lit): each goes to the group it is clearly closest to, or nowhere.
    public static func groups(_ faces: Faces, weak: Faces? = nil, options: Options, constraints: Constraints = Constraints()) -> [[Int64]] {
        guard !faces.ids.isEmpty, faces.dimension > 0 else { return [] }
        let faces = faces.canonical()
        var groups = cluster(Array(faces.ids.indices), in: faces, link: options.link, options: options, round: 0)
        groups = groups.flatMap { split($0, in: faces, constraints: constraints) }
        groups = merged(groups, in: faces, options: options, constraints: constraints)
        var result = groups.map { $0.map { faces.ids[$0] } }
        if let weak = weak?.canonical(), weak.dimension == faces.dimension, !groups.isEmpty {
            let centres = groups.map { centre(of: $0, in: faces) }
            // What each group's faces were said to be, kept up as faces join: a face named for one
            // person never joins another person's group, however alike the two look.
            var labels = groups.map { group in group.reduce(into: Set<String>()) { $0.formUnion(constraints.labels[faces.ids[$1]] ?? []) } }
            for row in weak.ids.indices {
                let own = constraints.labels[weak.ids[row]] ?? []
                var best = (similarity: -Float.infinity, group: 0), second = -Float.infinity
                for (group, centre) in centres.enumerated() where own.isEmpty || !constraints.conflict(own, labels[group]) {
                    let similarity = vDSP.dot(weak.row(row), centre)
                    if similarity > best.similarity {
                        second = best.similarity
                        best = (similarity, group)
                    } else if similarity > second {
                        second = similarity
                    }
                }
                if best.similarity >= options.attach, best.similarity - second >= options.attachMargin {
                    result[best.group].append(weak.ids[row])
                    labels[best.group].formUnion(own)
                }
            }
        }
        return result.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }

    /// A group may be re-grouped this many times, each 5% stricter, before it is kept as it is.
    static let maximumRounds = 6

    private static func cluster(_ members: [Int], in faces: Faces, link: Float, options: Options, round: Int) -> [[Int]] {
        let count = members.count
        guard count > options.minimumNeighbours else { return [] }
        let dimension = faces.dimension
        var rows = [Float](repeating: 0, count: count * dimension)
        for (row, member) in members.enumerated() { rows.replaceSubrange(row * dimension..<(row + 1) * dimension, with: faces.row(member)) }
        var columns = [Float](repeating: 0, count: count * dimension)
        vDSP_mtrans(rows, 1, &columns, 1, vDSP_Length(dimension), vDSP_Length(count))

        // Similarities of a block of faces with every face, a block at a time so memory stays small.
        let block = max(1, min(512, 4_000_000 / count))
        var similarity = [Float](repeating: 0, count: block * count)
        func eachBlock(_ visit: (_ first: Int, _ height: Int, _ similarity: [Float]) -> Void) {
            for first in stride(from: 0, to: count, by: block) {
                let height = min(block, count - first)
                rows.withUnsafeBufferPointer { rows in
                    vDSP_mmul(rows.baseAddress! + first * dimension, 1, columns, 1, &similarity, 1, vDSP_Length(height), vDSP_Length(count), vDSP_Length(dimension))
                }
                visit(first, height, similarity)
            }
        }

        var neighbours = [Int](repeating: 0, count: count)
        eachBlock { first, height, similarity in
            for row in 0..<height {
                var found = -1
                for column in 0..<count where similarity[row * count + column] >= link { found += 1 }
                neighbours[first + row] = found
            }
        }
        var isCore = neighbours.map { $0 >= options.minimumNeighbours }
        if options.density > 0 {
            var densest = [Int](repeating: 0, count: count)
            eachBlock { first, height, similarity in
                for row in 0..<height {
                    var most = 0
                    for column in 0..<count where similarity[row * count + column] >= link { most = max(most, neighbours[column]) }
                    densest[first + row] = most
                }
            }
            for face in 0..<count where Float(neighbours[face]) < options.density * Float(densest[face]) { isCore[face] = false }
        }

        var parent = Array(0..<count)
        func root(_ index: Int) -> Int {
            var index = index
            while parent[index] != index {
                parent[index] = parent[parent[index]]
                index = parent[index]
            }
            return index
        }
        var nearCores = [Int: [Int]]()
        eachBlock { first, height, similarity in
            for row in 0..<height {
                let face = first + row
                if isCore[face] {
                    for column in (face + 1)..<count where isCore[column] && similarity[row * count + column] >= link {
                        let a = root(face), b = root(column)
                        if a != b { parent[max(a, b)] = min(a, b) }
                    }
                } else if neighbours[face] > 0 {
                    nearCores[face] = (0..<count).filter { isCore[$0] && similarity[row * count + $0] >= link }
                }
            }
        }

        var byRoot = [Int: [Int]]()
        for face in 0..<count where isCore[face] { byRoot[root(face), default: []].append(face) }
        // A face on the edge joins only when the core faces near it agree on the group.
        for (face, cores) in nearCores {
            let roots = Set(cores.map(root))
            if roots.count == 1, let only = roots.first { byRoot[only]?.append(face) }
        }

        var groups = [[Int]]()
        for key in byRoot.keys.sorted() {
            let group = byRoot[key]!.sorted().map { members[$0] }
            if round < maximumRounds, isTooWide(group, in: faces, accept: options.accept) {
                // The same faces again, neighbours 5% closer: two people joined by a chain of look-alikes come apart.
                let stricter = 1 - (1 - link) * 0.95
                let parts = cluster(group, in: faces, link: stricter, options: options, round: round + 1)
                groups += parts.isEmpty ? [group] : parts
            } else {
                groups.append(group)
            }
        }
        return groups
    }

    private static func isTooWide(_ group: [Int], in faces: Faces, accept: Float) -> Bool {
        let centre = centre(of: group, in: faces)
        return group.contains { vDSP.dot(faces.row($0), centre) < accept }
    }

    /// A group holding faces the person told apart is divided so that no part holds two of them. The faces
    /// that carry labels go, in the order of their ids, to the nearest part none of their labels clash with,
    /// or to a new part when all clash: a face can be on one side of one "different" and the other side of
    /// the next, so no single label of it stands for its part. Every other face then goes to the nearest part.
    private static func split(_ group: [Int], in faces: Faces, constraints: Constraints) -> [[Int]] {
        let labelled = group.filter { !(constraints.labels[faces.ids[$0]] ?? []).isEmpty }.sorted { faces.ids[$0] < faces.ids[$1] }
        let sets = labelled.map { constraints.labels[faces.ids[$0]] ?? [] }
        // The faces a decision names share one set of labels: comparing the sets, not the faces, keeps this small.
        let distinct = Array(Set(sets))
        guard distinct.indices.contains(where: { a in distinct.indices.contains { b in a < b && constraints.conflict(distinct[a], distinct[b]) } }) else {
            return [group]
        }
        var parts = [(members: [Int], labels: Set<String>)]()
        for (member, labels) in zip(labelled, sets) {
            let row = faces.row(member)
            let fitting = parts.indices.filter { !constraints.conflict(parts[$0].labels, labels) }
            if let nearest = fitting.max(by: { vDSP.dot(row, centre(of: parts[$0].members, in: faces)) < vDSP.dot(row, centre(of: parts[$1].members, in: faces)) }) {
                parts[nearest].members.append(member)
                parts[nearest].labels.formUnion(labels)
            } else {
                parts.append(([member], labels))
            }
        }
        let centres = parts.map { centre(of: $0.members, in: faces) }
        let placed = Set(labelled)
        for member in group where !placed.contains(member) {
            let nearest = centres.indices.max { vDSP.dot(faces.row(member), centres[$0]) < vDSP.dot(faces.row(member), centres[$1]) }!
            parts[nearest].members.append(member)
        }
        return parts.map { $0.members.sorted() }
    }

    /// Merges groups whose centres are close, closest first, until none are left to merge.
    private static func merged(_ groups: [[Int]], in faces: Faces, options: Options, constraints: Constraints) -> [[Int]] {
        var groups = groups.sorted { $0[0] < $1[0] }
        for _ in 0..<8 {
            let count = groups.count
            guard count > 1 else { break }
            let dimension = faces.dimension
            var centres = [Float]()
            centres.reserveCapacity(count * dimension)
            for group in groups { centres += centre(of: group, in: faces) }
            var labels = groups.map { group in group.reduce(into: Set<String>()) { $0.formUnion(constraints.labels[faces.ids[$1]] ?? []) } }
            var transposed = [Float](repeating: 0, count: centres.count)
            vDSP_mtrans(centres, 1, &transposed, 1, vDSP_Length(dimension), vDSP_Length(count))
            var similarity = [Float](repeating: 0, count: count * count)
            vDSP_mmul(centres, 1, transposed, 1, &similarity, 1, vDSP_Length(count), vDSP_Length(count), vDSP_Length(dimension))
            var pairs = [(similarity: Float, a: Int, b: Int)]()
            for a in 0..<count {
                for b in (a + 1)..<count where similarity[a * count + b] >= options.merge { pairs.append((similarity[a * count + b], a, b)) }
            }
            guard !pairs.isEmpty else { break }
            pairs.sort { ($1.similarity, $0.a, $0.b) < ($0.similarity, $1.a, $1.b) }
            var parent = Array(0..<count)
            func root(_ index: Int) -> Int {
                var index = index
                while parent[index] != index { index = parent[index] }
                return index
            }
            var changed = false
            for pair in pairs {
                let a = root(pair.a), b = root(pair.b)
                guard a != b, !constraints.conflict(labels[a], labels[b]) else { continue }
                parent[max(a, b)] = min(a, b)
                labels[min(a, b)].formUnion(labels[max(a, b)])
                changed = true
            }
            guard changed else { break }
            var joined = [Int: [Int]]()
            for index in 0..<count { joined[root(index), default: []] += groups[index] }
            groups = joined.keys.sorted().map { joined[$0]!.sorted() }
        }
        return groups
    }

    public static func centre(of group: [Int], in faces: Faces) -> [Float] {
        var sum = [Float](repeating: 0, count: faces.dimension)
        for member in group { vDSP.add(sum, faces.row(member), result: &sum) }
        return FaceVector.normalized(sum)
    }

    /// Gives each new group the number of the old group most of whose faces it holds, so a group
    /// keeps its number while faces come and go; other groups get new numbers from `next` up.
    /// When two new groups each hold half of an old one, the larger share wins, then the earlier group.
    public static func numbered(_ groups: [[Int64]], previous: [Int64: Int], next: inout Int) -> [Int] {
        var oldSizes = [Int: Int]()
        for group in previous.values { oldSizes[group, default: 0] += 1 }
        var claims = [(shared: Int, group: Int, old: Int)]()
        for (index, group) in groups.enumerated() {
            var shared = [Int: Int]()
            for face in group { if let old = previous[face] { shared[old, default: 0] += 1 } }
            for (old, count) in shared where count * 2 >= oldSizes[old] ?? .max { claims.append((count, index, old)) }
        }
        claims.sort { ($1.shared, $0.group, $0.old) < ($0.shared, $1.group, $1.old) }
        var numbers = [Int?](repeating: nil, count: groups.count)
        var taken = Set<Int>()
        for claim in claims where numbers[claim.group] == nil && !taken.contains(claim.old) {
            numbers[claim.group] = claim.old
            taken.insert(claim.old)
        }
        next = max(next, (previous.values.max() ?? 0) + 1)
        return numbers.map { number in
            if let number { return number }
            defer { next += 1 }
            return next
        }
    }
}
