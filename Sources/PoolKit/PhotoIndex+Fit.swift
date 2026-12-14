import CoreGraphics
import Foundation
import PoolLicensingURLSession
@_spi(PoolCLI) import PoolModels
public import PoolProfile
@_spi(PoolCLI) import PoolProfileHead

extension PhotoIndex {
    /// How well each of the app's own items fits the person, read from their photos on the device, at once: a
    /// catalog comes back ordered by fit, and the options of the app's own form come back with the likely ones to
    /// select in advance (`PhotoFit.likely`) and an `unsure` where the photos do not say. Nobody is asked anything.
    ///
    /// Bring 20 to 500 items, each a few words or a picture. Each is embedded on the device by the search model
    /// (it must be installed: `prepare()`), and the index's vectors are read once: an item fits when many days of
    /// the last two years hold a photo like it. The same photos count as for a profile: the person's own photos
    /// and Live Photos, never screenshots or videos, each day once. Fits of text items and of picture items are
    /// measured apart and brought to one scale, 0 to 1; the bars were measured for SigLIP 2 on public photos, so
    /// another search model throws `notSupported`.
    ///
    /// It does not wait for indexing: the fits are read from the most recent stretch the index holds, and
    /// `PhotoFit.coverage` says how much of the two years that is. With under 30 days of photos indexed every item
    /// is `unsure` and `PhotoFit.unknown` says why: `stillIndexing` until nine tenths of the two years is indexed,
    /// `tooFewPhotos` after. An item reads `unlikely` early and may rise as more is indexed; `likely` does not fall.
    ///
    /// A fit ranks the items by how alike the person's photos and each item are, as a search does. It is not a
    /// finding about the person: nothing was measured that says a high fit means the item is true of them.
    ///
    /// An item is whatever the app writes or draws, as a search text is: the catalog's fixed list of subjects limits
    /// `profile(_:)`, not this call. What an app holds against a person's photos here is the app's to answer for.
    ///
    /// The fits are for use on the device and cannot be encoded. Only to send any of them, show them to the person
    /// as a `FitReview` and send the `SharedFit` they approve.
    @concurrent public func fit(of items: [FitItem]) async throws(PhotoIndexError) -> PhotoFit {
        try await fit(of: items, now: Date(), calendar: .current)
    }

    @concurrent func fit(of items: [FitItem], now: Date, calendar: Calendar) async throws(PhotoIndexError) -> PhotoFit {
        guard config.model.id == SearchModel.siglip2.id else {
            throw .notSupported("Fits are measured for SigLIP 2 only, not \(config.model.id).")
        }
        guard !items.isEmpty else { return PhotoFit(entries: []) }
        license.noteUse()
        let bars = items.map { item in if case .text = item.content { FitBars.siglip2Text } else { FitBars.siglip2Image } }
        let read = try await ownPhotos(now: now, calendar: calendar, { () async throws(PhotoIndexError) in FitTally(items: try await self.vectors(of: items)) }) { tally, _, daysAgo, vector in
            tally.add(daysAgo: daysAgo, vector: vector)
        }
        let unsure = { (reason: ProfileUnknown, coverage: Double) in
            PhotoFit(entries: items.map { .init(id: $0.id, fit: 0.5) }, unknown: reason, coverage: coverage)
        }
        guard let (tally, indexed) = read else { return unsure(.stillIndexing, 0) }
        let coverage = indexed.share(within: 0..<FitTally.window)
        guard tally.days >= 30 else { return unsure(indexed.isComplete || indexed.covers(0..<FitTally.window) ? .tooFewPhotos : .stillIndexing, coverage) }
        let scores = tally.scores()
        return PhotoFit(entries: items.indices.map { .init(id: items[$0].id, fit: bars[$0].fit(scores[$0])) }, coverage: coverage)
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
