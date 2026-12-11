import Foundation
@_spi(PoolCLI) import PoolIndex
import PoolLicensingURLSession
public import PoolProfile
import PoolProfileHead
@_spi(PoolCLI) import PoolSearch
import PoolSources

extension PhotoIndex {
    /// What the person's photos say about `traits`, as a draft that stays on the device: show it to the person as
    /// a `ProfileReview`, and send only the `SharedProfile` they approve.
    ///
    /// No model runs and no picture is loaded: the vectors the index holds are read once and scored by small
    /// scorers trained on public images. Only the person's own photos of the last three years count: no
    /// screenshots, videos or screen recordings. Each day counts once however many photos it holds, and a trait
    /// holds when it shows across many weeks, so one afternoon or one trip does not make an answer. Faces,
    /// people, the text in photos and places finer than the country are never read.
    ///
    /// An answer is `unknown` with its reason when the photos cannot say: `stillIndexing` for every trait while
    /// under four fifths of the library is indexed, `tooFewPhotos` under 30 days with photos, `needsLocation`,
    /// `noEvidence`. As for a search, photos the person no longer shares leave the index first, and while the
    /// library cannot say what it shares this throws that source error. A config without profile scorers for its
    /// search model throws `notSupported`.
    @concurrent public func profile(_ traits: [ProfileTrait] = ProfileCatalog.current.traits) async throws(PhotoIndexError) -> ProfileDraft {
        try await profile(traits, now: Date(), calendar: .current)
    }

    @concurrent func profile(_ traits: [ProfileTrait], now: Date, calendar: Calendar) async throws(PhotoIndexError) -> ProfileDraft {
        guard let head = config.makeProfileHead(), head.model == config.model.id else {
            throw .notSupported("This config has no profile scorers for \(config.model.id).")
        }
        license.noteUse()
        let store = try await readable()
        let index = StoreAdapter(store: store)
        var query = PhotoQuery()
        query.kinds = [.photo, .live]
        query.excludeScreenshots = true
        let today = calendar.startOfDay(for: now)
        // Twice at most: a photo that left the selection while the index was read may have counted.
        for _ in 0..<2 {
            if case .withheld(let reason) = try await keepReadable(reading: store, writing: nil) { throw .source(reason) }
            let progress = try index.progress()
            guard progress.total == 0 || (progress.embedded + progress.failed) * 5 >= progress.total * 4 else {
                return ProfileDraft(entries: traits.map { .init(trait: $0, answer: .unknown(.stillIndexing), examples: []) })
            }
            var evidence = ProfileEvidence(head: head)
            var read = [PhotoRecord]()
            try index.scan(query, withVectors: true) { photo, vector in
                if Task.isCancelled { throw PhotoIndexError.indexing(.cancelled) }
                guard let vector, let taken = photo.creationDate,
                      let daysAgo = calendar.dateComponents([.day], from: calendar.startOfDay(for: taken), to: today).day,
                      ProfileEvidence.reads(daysAgo: daysAgo) else { return }
                evidence.add(id: photo.id, daysAgo: daysAgo, country: photo.place?.split(separator: ", ").last.map(String.init), vector: vector)
                read.append(photo)
            }
            let stillShared = try await shared()
            if read.allSatisfy(stillShared) {
                return ProfileDraft(entries: evidence.answers(to: traits))
            }
        }
        throw .source(.unreadable("The photos the person shares kept changing while their profile was read."))
    }
}
