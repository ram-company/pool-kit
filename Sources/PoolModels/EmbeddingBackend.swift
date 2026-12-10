public import CoreGraphics

/// Turns a batch of images into unit vectors; one per set of compute units.
@_spi(PoolCLI) public protocol ImageEncoding<Failure>: Sendable {
    associatedtype Failure: Error
    var batchSize: Int { get }
    func embed(_ images: [CGImage]) async throws(Failure) -> [[Float]?]
    /// Waits out any stand-in the encoder started on while its real engine was compiling.
    func settle() async
    func unload() async
}

@_spi(PoolCLI) extension ImageEncoding {
    public func settle() async { }
    public func unload() async { }
}

/// Where an image encoder runs. The first indexing encoder takes the Neural Engine, a second the GPU.
@frozen public enum ComputeUnits: String, CaseIterable, Sendable, Codable {
    case all, neuralEngine, gpu, cpu

    public var name: String {
        switch self {
        case .all: "Core ML, all units (CPU+GPU+Neural Engine)"
        case .neuralEngine: "Core ML, CPU+Neural Engine"
        case .gpu: "Core ML, CPU+GPU"
        case .cpu: "Core ML, CPU only"
        }
    }
}

/// What a search model does for indexing and search. Each kind of model adopts it; the host picks one.
@_spi(PoolCLI) public protocol EmbeddingBackend<Failure>: Sendable {
    associatedtype Failure: Error
    var imageSide: CGFloat { get }
    /// The compute units of the first encoders, fastest first; the CPU always follows.
    var encoderOrder: [ComputeUnits] { get }
    /// The encoders of one indexing pass; batches go to whichever is free.
    func imageEncoders(count: Int) async throws(Failure) -> [any ImageEncoding<Failure>]
    func imageEncoder(_ units: ComputeUnits) async throws(Failure) -> any ImageEncoding<Failure>
    func embed(text: String) async throws(Failure) -> [Float]
    /// Whether loading the first encoder would compile it first: a load once per install that takes far longer than the next.
    func needsImageEncoderCompile() async -> Bool
    /// Compiles what loading the first encoder needs and lets it go, so the first pass does not wait for it. Returns at
    /// once when there is nothing to compile, the model's files missing included.
    func compileImageEncoder() async throws(Failure)
}

@_spi(PoolCLI) extension EmbeddingBackend {
    public var encoderOrder: [ComputeUnits] { [.neuralEngine, .gpu] }

    /// Nothing to compile ahead: a backend that compiles on first load says so itself.
    public func needsImageEncoderCompile() async -> Bool { false }
    public func compileImageEncoder() async throws(Failure) { }

    public func imageEncoders(count: Int) async throws(Failure) -> [any ImageEncoding<Failure>] {
        // A third encoder on the CPU adds about a third on an M4 Pro (347 to 451 photos/s in `pool bench`).
        var encoders = [any ImageEncoding<Failure>]()
        for units in (encoderOrder + [.cpu]).prefix(count) { encoders.append(try await imageEncoder(units)) }
        return encoders
    }
}
