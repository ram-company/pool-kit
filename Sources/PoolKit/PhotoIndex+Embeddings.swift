public import CoreGraphics
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexPipeline
import PoolLicensingURLSession
@_spi(PoolCLI) public import PoolModels
@_spi(PoolCLI) import PoolSearch
public import PoolSources

extension PhotoIndex {
    /// `image`'s embedding from the config's search model, as the index embeds a photo: a crop, a camera frame or a
    /// picture from elsewhere, compared with `Embedding.similarity(to:)` or a photo's `embedding(of:)`. The image
    /// encoder loads on the first call (the model must be installed: `prepare()`), is shared by the calls that
    /// follow and is let go a minute after the last one. It is not a pass's encoder, so it runs while a pass does.
    /// For several images, `embeddings(of:)` fills the encoder's batches and is much faster.
    @concurrent public func embedding(of image: CGImage) async throws(PhotoIndexError) -> Embedding {
        guard let embedding = try await embeddings(of: [image]).first else { throw .picture(.unreadable("The image gave no embedding.")) }
        return embedding
    }

    /// The images' embeddings in their order, as `embedding(of:)` gives each, run in the encoder's full batches.
    /// An image the model cannot read throws `picture.unreadable`.
    @concurrent public func embeddings(of images: [CGImage]) async throws(PhotoIndexError) -> [Embedding] {
        license.noteUse()
        guard !images.isEmpty else { return [] }
        let backend = try model()
        let vectors = try await embeddings.embed(images) { () async throws(PhotoIndexError) -> any ImageEncoding<PhotoIndexError> in
            try await backend.imageEncoder(backend.encoderOrder.first ?? .neuralEngine)
        }
        return try vectors.map { vector throws(PhotoIndexError) in
            guard let vector, let embedding = Embedding(model: config.model.signature, values: vector) else {
                throw .picture(.unreadable("The model could not read one of the images."))
            }
            return embedding
        }
    }

    /// `text`'s embedding, as a search embeds its text. A config made with `searchesText: false` throws `.notSupported`.
    @concurrent public func embedding(of text: String) async throws(PhotoIndexError) -> Embedding {
        license.noteUse()
        guard let embedding = Embedding(model: config.model.signature, values: try await model().embed(text: text)) else {
            throw .model(.loadFailed("The model gave no usable vector for the text."))
        }
        return embedding
    }

    /// The embedding the index holds for `photo`, read without running the model: nil while it is not embedded,
    /// when the index does not hold it, or when the person no longer shares it. As for a search, photos the person no
    /// longer shares leave the index first, and while the library cannot say what it shares this throws that source error.
    @concurrent public func embedding(of photo: PhotoRecord) async throws(PhotoIndexError) -> Embedding? {
        let values = try await stored(of: photo) { store throws(IndexError) in try store.vector(for: photo.id) }
        return values.flatMap { Embedding(model: config.model.signature, values: $0) }
    }

    /// `image`'s similarity to each of `texts`, in their order: which of a few labels fits a picture best
    /// ("a shirt", "jeans", "sneakers"). Cosine similarities, on the scale of `Match.score`, not probabilities:
    /// compare them with each other, or with a bar measured for the model.
    @concurrent public func similarities(of image: CGImage, to texts: [String]) async throws(PhotoIndexError) -> [Double] {
        let picture = try await embedding(of: image)
        var scores = [Double]()
        for text in texts { scores.append(picture.similarity(to: try await embedding(of: text)) ?? 0) }
        return scores
    }
}

/// The image encoder the embeddings an app asks for share: loaded once for calls that overlap, and let go after
/// `idleTime` without a call, so a model that is only asked now and then does not stay in memory.
actor EncoderLease {
    private let idleTime: Duration

    init(idleTime: Duration = .seconds(60)) {
        self.idleTime = idleTime
    }

    private var encoder: Task<Result<any ImageEncoding<PhotoIndexError>, PhotoIndexError>, Never>?
    private var inUse = 0
    private var idle: Task<Void, Never>?

    /// The images' vectors in their order, nil for one the encoder could not read, in the encoder's batches.
    func embed(
        _ images: [CGImage], load: @escaping @Sendable () async throws(PhotoIndexError) -> any ImageEncoding<PhotoIndexError>,
    ) async throws(PhotoIndexError) -> [[Float]?] {
        idle?.cancel()
        inUse += 1
        defer {
            inUse -= 1
            if inUse == 0 { letGoWhenIdle() }
        }
        let loading = encoder ?? Task { () async -> Result<any ImageEncoding<PhotoIndexError>, PhotoIndexError> in
            do throws(PhotoIndexError) { return .success(try await load()) } catch { return .failure(error) }
        }
        encoder = loading
        let loaded: any ImageEncoding<PhotoIndexError>
        // A cold load does not look at cancellation: a caller that leaves is let go, and the load goes on for the next.
        switch await Indexer<PhotoIndexError>.unlessCancelled({ await loading.value }) {
        case .success(let made)?: loaded = made
        case .failure(let error)?:
            // A load that failed is tried again by the next call.
            if encoder == loading { encoder = nil }
            throw error
        case nil:
            Task { await dropIfFailed(loading) }
            throw .model(.cancelled)
        }
        let batch = max(loaded.batchSize, 1)
        var vectors = [[Float]?]()
        vectors.reserveCapacity(images.count)
        for start in stride(from: 0, to: images.count, by: batch) {
            if Task.isCancelled { throw .model(.cancelled) }
            vectors += try await loaded.embed(Array(images[start..<min(start + batch, images.count)]))
        }
        return vectors
    }

    /// A load its caller left has nobody to see it fail: the next call would be given the old failure.
    private func dropIfFailed(_ loading: Task<Result<any ImageEncoding<PhotoIndexError>, PhotoIndexError>, Never>) async {
        if case .failure = await loading.value, encoder == loading { encoder = nil }
    }

    private func letGoWhenIdle() {
        idle = Task { [weak self, idleTime] in
            try? await Task.sleep(for: idleTime)
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() async {
        guard inUse == 0, let loading = encoder else { return }
        encoder = nil
        if case .success(let loaded) = await loading.value { await loaded.unload() }
    }
}
