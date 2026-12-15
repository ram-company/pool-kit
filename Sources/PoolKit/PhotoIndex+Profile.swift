import Foundation
@_spi(PoolCLI) import PoolIndex
import PoolLicensingURLSession
public import PoolProfile
@_spi(PoolCLI) import PoolProfileHead
@_spi(PoolCLI) import PoolSearch
import PoolSources

extension PhotoIndex {
    /// What the person's photos say about `traits`, read on the device at once: nobody is asked anything, and the
    /// app uses the profile as it comes back. Only a profile that is to leave the phone goes through a
    /// `ProfileReview`, where the person approves a `SharedProfile`.
    ///
    /// No model runs and no picture is loaded: the vectors the index holds are read once and scored by small
    /// scorers trained on public images. The photos, their vectors and the profile are sent nowhere. With a
    /// publishable key the License Check counts this as a use, as it does a search, and it sends the app's id and
    /// an install id, never anything read from a photo. Photos and Live Photos count, never screenshots,
    /// videos or screen recordings; a picture saved from another app counts like one the person took. Travel
    /// abroad reads the last three years and every other trait the last two. A day shows something with two
    /// photos of it taken at least two minutes apart, or, for the signals whose look-alikes are rare enough, with
    /// one clear photo; it counts once however many it holds; outings are counted by the week, so one trip does not
    /// make a value. Faces, people, the text in photos and places finer than the country are never read.
    ///
    /// It does not wait for indexing: a pass indexes newest first, so the profile is read from the most recent stretch
    /// the index holds, and each entry's `coverage` says how much of its own time window that is. Read it again as
    /// indexing goes on. A value that says something shows comes early, worked out as if the part of the most recent
    /// year not yet read showed nothing, so a few days at the top of the library do not make a yes that the rest takes
    /// back. It can still fall as the year before is read: it is the share of days that show the thing, and older days
    /// without it lower that share. So a dog that arrived two months ago reads likely at first and not likely once two
    /// years are read; `newPet` is the trait for that. One that rests on something not showing (a "no", too few days,
    /// no country, a pet called new) is `unknown(.stillIndexing)` until nine tenths of the most recent year is indexed
    /// (of the whole window for travel abroad and a new pet); after that the reasons are `tooFewPhotos` under 30 days
    /// with photos, `needsLocation` and `noEvidence`.
    ///
    /// Photos that could not be embedded are not read as showing nothing: once nothing is left to embed, an entry
    /// `isSettled` even with `coverage` under 1, and a value that rests on something not showing is `tooFewPhotos`
    /// when under nine tenths of its window could be read.
    ///
    /// While a pass is paused (heat, power) the values that wait stay `stillIndexing` with the coverage reached;
    /// `status` says that it is paused and why.
    ///
    /// As for a search, photos the person no longer shares leave the index first, and while the library cannot
    /// say what it shares this throws that source error. The scorers ship with the package for SigLIP 2; a config
    /// with another search model, or with its scorers taken out, throws `notSupported`.
    @concurrent public func profile(_ traits: [ProfileTrait] = ProfileCatalog.current.traits) async throws(PhotoIndexError) -> PhotoProfile {
        try await profile(traits, now: Date(), calendar: .current)
    }

    @concurrent func profile(_ traits: [ProfileTrait], now: Date, calendar: Calendar) async throws(PhotoIndexError) -> PhotoProfile {
        guard let head = config.makeProfileHead(), head.model == config.model.id else {
            throw .notSupported("This config has no profile scorers for \(config.model.id).")
        }
        license.noteUse()
        let read = try await ownPhotos(now: now, calendar: calendar, { () throws(PhotoIndexError) in ProfileEvidence(head: head) }) { evidence, photo, daysAgo, vector in
            guard ProfileEvidence.reads(daysAgo: daysAgo) else { return false }
            evidence.add(id: photo.id, daysAgo: daysAgo, taken: photo.creationDate?.timeIntervalSinceReferenceDate ?? 0, country: photo.place?.split(separator: ", ").last.map(String.init), vector: vector)
            return true
        }
        guard let (evidence, coverage) = read else {
            return PhotoProfile(entries: traits.map { .init(trait: $0, value: .unknown(.stillIndexing), coverage: 0) }, library: .init(photos: 0, days: 0))
        }
        return PhotoProfile(entries: evidence.entries(for: traits, coverage: coverage, today: calendar.startOfDay(for: now), calendar: calendar), library: .init(photos: evidence.photos, days: evidence.dayCount))
    }

    /// How much of the person's own recent photos the index holds, by week: the one place Profile reads how far
    /// listing and indexing have got. Listed photos are the rows the index has, as far back as the library's
    /// listing has reached; those with a vector are counted by the read. Nil while nothing of the library is listed.
    private func listed(
        _ query: PhotoQuery, in store: OpenedIndex, today: Date, calendar: Calendar, daysAgo: (PhotoRecord) -> Int?,
    ) throws(PhotoIndexError) -> IndexCoverage? {
        var coverage = IndexCoverage()
        do throws(IndexError) {
            let progress = try store.progress()
            coverage.isComplete = progress.isComplete
            switch try config.photoLibrary.map({ source throws(IndexError) in try store.listingReach(source: source.id) }) ?? .whole {
            case .whole: break
            case .none: return nil
            case .open(let reach):
                guard progress.embedded > 0 else { return nil }
                let days = reach.after.flatMap { calendar.dateComponents([.day], from: calendar.startOfDay(for: $0), to: today).day } ?? 0
                coverage.listedWeeks = max(days, 0) / 7
            }
            guard progress.embedded > 0 || progress.isComplete else { return nil }
        } catch { throw .index(error) }
        try StoreAdapter(store: store).scan(query, withVectors: false) { photo, _ in
            if let days = daysAgo(photo) { coverage.list(daysAgo: days) }
        }
        return coverage
    }

    /// Reads the person's own dated photos and Live Photos of the last three years once, each with how many days
    /// ago it was taken and its stored vector, into a tally, and says how much of those years the index covers;
    /// nil until the library's listing has begun and a pass has stored its first vector (or listed an empty library), before `make` is asked for the empty tally. `add` says whether it
    /// counted the photo. Photos the person no longer shares leave the index first, and none that leaves during
    /// the read is counted.
    func ownPhotos<Tally>(
        now: Date, calendar: Calendar, _ make: () async throws(PhotoIndexError) -> Tally,
        _ add: (inout Tally, PhotoRecord, Int, UnsafeBufferPointer<Float16>) -> Bool,
    ) async throws(PhotoIndexError) -> (Tally, IndexCoverage)? {
        let store = try await readable()
        let index = StoreAdapter(store: store)
        var query = PhotoQuery()
        query.kinds = [.photo, .live]
        query.excludeScreenshots = true
        let today = calendar.startOfDay(for: now)
        query.from = calendar.date(byAdding: .day, value: -ProfileEvidence.window * 7, to: today)
        let daysAgo = { (photo: PhotoRecord) -> Int? in
            guard let taken = photo.creationDate, let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: taken), to: today).day,
                  ProfileEvidence.reads(daysAgo: days) else { return nil }
            return days
        }
        let library = config.photoLibrary?.id
        var empty: Tally?
        // Twice at most: a photo that left the selection while the index was read may have counted.
        for _ in 0..<2 {
            if case .withheld(let reason) = try await keepReadable(reading: store, writing: nil) { throw .source(reason) }
            guard var coverage = try listed(query, in: store, today: today, calendar: calendar, daysAgo: daysAgo) else { return nil }
            let start: Tally
            if let empty { start = empty } else { start = try await make() }
            empty = start
            var tally = start
            var read = [String]()
            try index.scan(query, withVectors: true) { photo, vector in
                if Task.isCancelled { throw PhotoIndexError.indexing(.cancelled) }
                guard let vector, let days = daysAgo(photo) else { return }
                coverage.index(daysAgo: days)
                if add(&tally, photo, days, vector), photo.source == library { read.append(photo.id) }
            }
            if try await stillShares(read) { return (tally, coverage) }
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
