import CoreGraphics
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) import PoolLicensingURLSession
@_spi(PoolCLI) import PoolModels

extension PhotoIndex {
    /// Lists the config's photo library into the index and stops there: no photo is loaded and no model is made,
    /// loaded or asked for, so it runs while the model still downloads. What it lists is what a search by filters
    /// alone and `locations(in:)` answer from: each photo's date, location, kind, whether it is a favourite or a screenshot, its albums
    /// and events, and its place once the place files are installed. Call it beside `prepare()` on a first launch.
    ///
    /// The Photos library, never listed before, is saved run by run as it is read, newest first, so the first photos
    /// are in the index within the first second and a search meanwhile answers from those listed so far. Once a
    /// listing has ended, a library that keeps a history of its changes, as Photos does under full access, is asked
    /// only what changed since: the next `index()` does not list it again, and neither does the next call here.
    /// `status` follows the listing and ends at `.idle`, or at `.ready` when every photo listed has its vector already.
    ///
    /// It goes through the same writer as `index()` and takes its turn: asked while a pass of the directory runs in
    /// this process it waits for it, and an `index()` asked meanwhile waits for the listing; while another process
    /// indexes the directory it throws `IndexError.indexerRunning`. Cancel the task to leave: the call throws
    /// `.indexing(.cancelled)` and what was saved stays. A listing cut short is not tried again by itself, and it
    /// leaves nothing in `unfinished`: the next call or pass lists the library again from its newest photo. The power
    /// setting does not hold it back. As before a pass, photos the person no longer shares leave the index first.
    @discardableResult
    @concurrent public func listLibrary() async throws(PhotoIndexError) -> IndexSummary {
        license.noteUse()
        return try await writer.pass(for: listings, open: opener(.writing), progress: { _ in }) { [self] store, publish in
            do throws(PhotoIndexError) {
                if case .withheld(let reason) = try await keepReadable(reading: store, writing: store) { throw .source(reason) }
                var options = config.indexOptions
                // Whatever the config's passes do, this one lists stills, at once, and touches nothing a pass has stored.
                (options.job, options.pause, options.retryFailures) = (.stills, nil, false)
                options.embeds = false
                options.loadsModelWhileListing = false
                options.heard = { [writer] in writer.heardWork() }
                let indexer = listingIndexer(on: store)
                let sources = [config.photoLibrary].compactMap(\.self)
                let listed = await following(indexer, publish: publish) { () async -> Result<IndexSummary, PhotoIndexError> in
                    do throws(IndexingError<PhotoIndexError>) {
                        return .success(try await indexer.update(sources: sources, options: options))
                    } catch {
                        return .failure(PhotoIndexError(error))
                    }
                }
                let summary = try listed.get()
                await pictures.keepIndexed(in: store)
                publish(summary.progress.isComplete ? .ready(summary.progress) : .idle)
                return .success(summary)
            } catch PhotoIndexError.index(.cancelled) {
                return .failure(.indexing(.cancelled))
            } catch {
                return .failure(error)
            }
        }
    }
}

extension PhotoIndex {
    /// An indexer for work that embeds nothing, a listing or a face job: it never makes or loads the search model.
    func listingIndexer(on store: OpenedIndex) -> Indexer<PhotoIndexError> {
        Indexer(store: store, embedding: NoModel(), text: config.textReader, places: PlacesAdapter(base: config.places))
    }
}

/// The model of a listing, which embeds nothing: it is never asked.
private struct NoModel: EmbeddingBackend {
    var imageSide: CGFloat { 0 }

    func imageEncoder(_ units: ComputeUnits) async throws(PhotoIndexError) -> any ImageEncoding<PhotoIndexError> {
        throw .notSupported("A listing embeds nothing.")
    }

    func embed(text: String) async throws(PhotoIndexError) -> [Float] {
        throw .notSupported("A listing embeds nothing.")
    }
}
