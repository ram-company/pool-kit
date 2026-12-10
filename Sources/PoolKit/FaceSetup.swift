public import Foundation
public import PoolFaces
@_spi(PoolCLI) import PoolFaceGrouping
import PoolFacesCoreML
import PoolFacesVision

/// The face model `PhotoIndex` reads faces with and how it groups them into people. PoolKit ships no
/// face model: an app sets `PoolConfig.faces` to a setup from an adapter package, or to the open model
/// it installed. Nothing loads until faces are read.
public struct FaceSetup: Sendable {
    /// Names the model, as its vectors are kept: the reader's `source`, known without loading the model.
    public var source: String
    /// Loads the reader; called once for each `readFaces()`.
    public var makeReader: @Sendable () throws(FaceModelError) -> any FaceReading
    /// The grouper for vectors of the source it is given.
    public var makeGrouper: @Sendable (_ source: String) -> any FaceGrouper
    /// Whether the model's files are there, asked without loading it: `index()` reads faces only once they are, and
    /// remembers the faces it owes until then. True unless the setup says otherwise.
    public var isInstalled: @Sendable () -> Bool

    public init(
        source: String, makeReader: @escaping @Sendable () throws(FaceModelError) -> any FaceReading,
        makeGrouper: @escaping @Sendable (_ source: String) -> any FaceGrouper,
    ) {
        self.init(source: source, makeReader: makeReader, makeGrouper: makeGrouper, isInstalled: { true })
    }

    public init(
        source: String, makeReader: @escaping @Sendable () throws(FaceModelError) -> any FaceReading,
        makeGrouper: @escaping @Sendable (_ source: String) -> any FaceGrouper, isInstalled: @escaping @Sendable () -> Bool,
    ) {
        self.source = source
        self.makeReader = makeReader
        self.makeGrouper = makeGrouper
        self.isInstalled = isInstalled
    }

    /// Vision finds the faces and the embedder `makeEmbedder` loads gives each its vector; faces are
    /// grouped with the settings measured for `source`.
    public static func vision(source: String, makeEmbedder: @escaping @Sendable () throws(FaceModelError) -> any FaceEmbedder) -> FaceSetup {
        FaceSetup(source: source) { () throws(FaceModelError) -> any FaceReading in
            VisionFaceReader(embedder: try makeEmbedder())
        } makeGrouper: { source in
            PoolFaceGrouper.tuned(for: source)
        }
    }

    /// An open face model (`sface`, `auraface`) installed under `directory` in its `FaceModels` folder,
    /// as the converter writes it. Reading throws `FaceModelError.unreadable` while it is not there.
    public static func openModel(_ id: String, in directory: URL) -> FaceSetup {
        var setup = vision(source: id) { () throws(FaceModelError) -> any FaceEmbedder in
            guard let model = FaceModel.catalog.first(where: { $0.id == id }) else { throw .unreadable("There is no open face model called \(id).") }
            guard model.isInstalled(in: directory) else { throw .unreadable("The face model \(id) is not installed in \(directory.path).") }
            return try CoreMLFaceEmbedder(folder: model.directory(in: directory))
        }
        setup.isInstalled = { FaceModel.catalog.first { $0.id == id }?.isInstalled(in: directory) ?? false }
        return setup
    }
}
