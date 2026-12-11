import CoreGraphics
import Foundation
import PoolLicensingURLSession
@_spi(PoolCLI) import PoolModels
public import PoolProfile
@_spi(PoolCLI) import PoolProfileHead

extension PhotoIndex {
    /// How well each of the app's own items fits the person, read from their photos on the device: a catalog comes
    /// back ordered by fit, and a quiz's options come back with the likely ones to tick (`FitDraft.likely`) and an
    /// `unsure` where the photos do not say.
    ///
    /// Bring 20 to 500 items, each a few words or a picture. Each is embedded by the search model (it must be
    /// installed: `prepare()`), and the index's vectors are read once: an item fits when many days of the last two
    /// years hold a photo like it. The same photos count as for a profile: the person's own photos and Live Photos,
    /// never screenshots or videos, each day once. Fits of text items and of picture items are measured apart and
    /// brought to one scale, 0 to 1; the bars were measured for SigLIP 2 on public photos, so another search model
    /// throws `notSupported`.
    ///
    /// The draft is for use on the device and cannot be encoded. To send any of it, show it to the person as a
    /// `FitReview` and send the `SharedFit` they approve. While under four fifths of the library is indexed, or
    /// with under 30 days of photos, every item is `unsure` and `FitDraft.unknown` says why.
    @concurrent public func fit(of items: [FitItem]) async throws(PhotoIndexError) -> FitDraft {
        try await fit(of: items, now: Date(), calendar: .current)
    }

    @concurrent func fit(of items: [FitItem], now: Date, calendar: Calendar) async throws(PhotoIndexError) -> FitDraft {
        guard config.model.id == SearchModel.siglip2.id else {
            throw .notSupported("Fits are measured for SigLIP 2 only, not \(config.model.id).")
        }
        guard !items.isEmpty else { return FitDraft(entries: []) }
        license.noteUse()
        let bars = items.map { item in if case .text = item.content { FitBars.siglip2Text } else { FitBars.siglip2Image } }
        let tally = try await ownPhotos(now: now, calendar: calendar, { () async throws(PhotoIndexError) in FitTally(items: try await self.vectors(of: items)) }) { tally, _, daysAgo, vector in
            tally.add(daysAgo: daysAgo, vector: vector)
        }
        let unsure = { (reason: ProfileUnknown) in FitDraft(entries: items.map { .init(id: $0.id, fit: 0.5) }, unknown: reason) }
        guard let tally else { return unsure(.stillIndexing) }
        guard tally.days >= 30 else { return unsure(.tooFewPhotos) }
        let scores = tally.scores()
        return FitDraft(entries: items.indices.map { .init(id: items[$0].id, fit: bars[$0].fit(scores[$0])) })
    }

    /// Each item's vector, in order: the pictures in the encoder's batches, the texts one by one.
    private func vectors(of items: [FitItem]) async throws(PhotoIndexError) -> [[Float]] {
        var vectors = [[Float]](repeating: [], count: items.count)
        var pictures = [(index: Int, image: CGImage)]()
        for (index, item) in items.enumerated() {
            switch item.content {
            case .text(let text): vectors[index] = try await embedding(of: text).values
            case .image(let image): pictures.append((index, image))
            }
        }
        for (picture, embedding) in zip(pictures, try await embeddings(of: pictures.map(\.image))) { vectors[picture.index] = embedding.values }
        return vectors
    }
}
