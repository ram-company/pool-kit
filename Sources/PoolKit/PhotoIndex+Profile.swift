import Foundation
@_spi(PoolCLI) import PoolIndex
import PoolLicensingURLSession
public import PoolProfile
@_spi(PoolCLI) import PoolProfileHead
@_spi(PoolCLI) import PoolSearch
import PoolSources

extension PhotoIndex {
    /// What the person's photos say about `traits`, as a draft that stays on the device: show it to the person as
    /// a `ProfileReview`, and send only the `SharedProfile` they approve.
    ///
    /// No model runs and no picture is loaded: the vectors the index holds are read once and scored by small
    /// scorers trained on public images. Photos and Live Photos count, never screenshots, videos or screen
    /// recordings; a picture saved from another app counts like one the person took. Travel abroad reads the last
    /// three years and every other trait the last two. Each day counts once however many photos it holds, and a
    /// trait is judged by the weeks that show it, so one afternoon does not make an answer. Faces, people, the
    /// text in photos and places finer than the country are never read.
    ///
    /// An answer is `unknown` with its reason when the photos cannot say: `stillIndexing` for every trait while
    /// under four fifths of the library is indexed, `tooFewPhotos` under 30 days with photos, `needsLocation`,
    /// `noEvidence`. As for a search, photos the person no longer shares leave the index first, and while the
    /// library cannot say what it shares this throws that source error. A config without profile scorers for its
    /// search model throws `notSupported`: the standard one has none until trained scorers ship with the package,
    /// which is why this is not yet part of the surface a plain `import PoolKit` shows.
    @_spi(PoolCLI) @concurrent public func profile(_ traits: [ProfileTrait] = ProfileCatalog.current.traits) async throws(PhotoIndexError) -> ProfileDraft {
        try await profile(traits, now: Date(), calendar: .current)
    }

    @concurrent func profile(_ traits: [ProfileTrait], now: Date, calendar: Calendar) async throws(PhotoIndexError) -> ProfileDraft {
        guard let head = config.makeProfileHead(), head.model == config.model.id else {
            throw .notSupported("This config has no profile scorers for \(config.model.id).")
        }
        license.noteUse()
        let evidence = try await ownPhotos(now: now, calendar: calendar, { () throws(PhotoIndexError) in ProfileEvidence(head: head) }) { evidence, photo, daysAgo, vector in
            guard ProfileEvidence.reads(daysAgo: daysAgo) else { return false }
            evidence.add(id: photo.id, daysAgo: daysAgo, country: photo.place?.split(separator: ", ").last.map(String.init), vector: vector)
            return true
        }
        guard let evidence else { return ProfileDraft(entries: traits.map { .init(trait: $0, answer: .unknown(.stillIndexing), examples: []) }) }
        return ProfileDraft(entries: evidence.answers(to: traits))
    }

    /// Reads the person's own dated photos and Live Photos once, each with how many days ago it was taken and its
    /// stored vector, into a tally; nil while under four fifths of the library is indexed, before `make` is asked
    /// for the empty tally. `add` says whether it counted the photo. Photos the person no longer shares leave the
    /// index first, and none that leaves during the read is counted.
    func ownPhotos<Tally>(
        now: Date, calendar: Calendar, _ make: () async throws(PhotoIndexError) -> Tally,
        _ add: (inout Tally, PhotoRecord, Int, UnsafeBufferPointer<Float16>) -> Bool,
    ) async throws(PhotoIndexError) -> Tally? {
        let store = try await readable()
        let index = StoreAdapter(store: store)
        var query = PhotoQuery()
        query.kinds = [.photo, .live]
        query.excludeScreenshots = true
        let today = calendar.startOfDay(for: now)
        let library = config.photoLibrary?.id
        var empty: Tally?
        // Twice at most: a photo that left the selection while the index was read may have counted.
        for _ in 0..<2 {
            if case .withheld(let reason) = try await keepReadable(reading: store, writing: nil) { throw .source(reason) }
            let progress = try index.progress()
            guard progress.total == 0 || (progress.embedded + progress.failed) * 5 >= progress.total * 4 else { return nil }
            let start: Tally
            if let empty { start = empty } else { start = try await make() }
            empty = start
            var tally = start
            var read = [String]()
            try index.scan(query, withVectors: true) { photo, vector in
                if Task.isCancelled { throw PhotoIndexError.indexing(.cancelled) }
                guard let vector, let taken = photo.creationDate,
                      let daysAgo = calendar.dateComponents([.day], from: calendar.startOfDay(for: taken), to: today).day, daysAgo >= 0 else { return }
                if add(&tally, photo, daysAgo, vector), photo.source == library { read.append(photo.id) }
            }
            if try await stillShares(read) { return tally }
        }
        throw .source(.unreadable("The photos the person shares kept changing while they were read."))
    }

    /// Whether the person still shares every one of the library's photos in `ids`.
    private func stillShares(_ ids: [String]) async throws(PhotoIndexError) -> Bool {
        guard let source = config.photoLibrary else { return true }
        switch await source.readable() {
        case .all: return true
        case .withheld(let reason): throw .source(reason)
        case .only(let shared): return ids.allSatisfy(shared.contains)
        }
    }
}
