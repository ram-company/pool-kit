public import CoreGraphics
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) public import PoolModels
@_spi(PoolCLI) import PoolSearch
public import PoolSources

extension PhotoIndex {
    /// `image`'s embedding from the config's search model, as the index embeds a photo: a crop, a camera frame or a
    /// picture from elsewhere, compared with `Embedding.similarity(to:)` or a photo's `embedding(of:)`. The image
    /// encoder loads on the first call (the model must be installed: `prepare()`), is shared by the calls that
    /// follow and is let go a minute after the last one. It is not a pass's encoder, so it runs while a pass does.
    @concurrent public func embedding(of image: CGImage) async throws(PhotoIndexError) -> Embedding {
        let backend = try model()
        let values = try await embeddings.embed(image) { () async throws(PhotoIndexError) -> any ImageEncoding<PhotoIndexError> in
            try await backend.imageEncoder(backend.encoderOrder.first ?? .neuralEngine)
        }
        return try embedding(values)
    }

    /// `text`'s embedding, as a search embeds its text.
    @concurrent public func embedding(of text: String) async throws(PhotoIndexError) -> Embedding {
        try embedding(try await model().embed(text: text))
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

    private func embedding(_ values: [Float]) throws(PhotoIndexError) -> Embedding {
        guard let embedding = Embedding(model: config.model.signature, values: values) else {
            throw .model(.loadFailed("The model gave no usable vector."))
        }
        return embedding
    }
}

/// The image encoder the embeddings an app asks for share: loaded once for calls that overlap, and let go after
/// `idleTime` without a call, so a model that is only asked now and then does not stay in memory.
actor EncoderLease {
    static let idleTime = Duration.seconds(60)

    private var encoder: Task<Result<any ImageEncoding<PhotoIndexError>, PhotoIndexError>, Never>?
    private var inUse = 0
    private var idle: Task<Void, Never>?

    func embed(
        _ image: CGImage, load: @escaping @Sendable () async throws(PhotoIndexError) -> any ImageEncoding<PhotoIndexError>,
    ) async throws(PhotoIndexError) -> [Float] {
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
        switch await loading.value {
        case .success(let made): loaded = made
        case .failure(let error):
            // A load that failed is tried again by the next call.
            if encoder == loading { encoder = nil }
            throw error
        }
        if Task.isCancelled { throw .indexing(.cancelled) }
        guard let values = try await loaded.embed([image]).first ?? nil else {
            throw .source(.unreadable("The image could not be read for its embedding."))
        }
        return values
    }

    private func letGoWhenIdle() {
        idle = Task { [weak self] in
            try? await Task.sleep(for: Self.idleTime)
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
