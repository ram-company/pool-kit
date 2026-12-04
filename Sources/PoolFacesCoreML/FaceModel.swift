@preconcurrency public import CoreML
public import Foundation
public import PoolFaces

/// An open face model a host can convert and install. Both are Apache 2.0.
public struct FaceModel: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String
    public var license: String
    public var source: URL

    static let sface = FaceModel(
        id: "sface", name: "SFace", summary: "A small face model (128 numbers a face), from the OpenCV model zoo.",
        license: "Apache 2.0", source: URL(string: "https://huggingface.co/opencv/face_recognition_sface")!)
    static let auraface = FaceModel(
        id: "auraface", name: "AuraFace v1", summary: "A large, more accurate face model (512 numbers a face), from fal.",
        license: "Apache 2.0", source: URL(string: "https://huggingface.co/fal/AuraFace-v1")!)
    public static let catalog = [sface, auraface]

    /// The folder in a host's data folder that holds one folder for each installed model.
    public static let folderName = "FaceModels"
    /// Written into a model's folder as the last step of its install: a folder without it is no installed model.
    public static let completeMark = ".complete"
    /// The compiled model inside a model's folder.
    public static let compiledModelName = "face.mlmodelc"

    /// Where this model is installed under the host's data folder `root`.
    public func directory(in root: URL) -> URL { root.appending(path: Self.folderName).appending(path: id) }

    public func isInstalled(in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory(in: root).appending(path: Self.completeMark).path)
    }

    /// What the converter writes beside the model: its sizes, and what it was made from.
    struct Manifest: Sendable, Hashable, Codable {
        var format: String?
        var id: String
        var name: String?
        var revision: Int?
        var hubRevision: String?
        var inputSize: Int
        var dimension: Int
        var weights: String?

        static let fileName = "pool-face-model.json"

        /// Changes whenever the vectors would: another converter revision, weights or upstream commit.
        var signature: String { "r\(revision ?? 1)|\(weights ?? "float16")|\((hubRevision ?? "").prefix(12))" }

        static func load(from folder: URL) throws(FaceModelError) -> Manifest {
            let manifest: Manifest
            do {
                manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appending(path: fileName)))
            } catch {
                throw .unreadable("\(fileName): \(error.localizedDescription)")
            }
            guard manifest.format == nil || manifest.format == "pool-face-model/1" else {
                throw .unreadable("\(fileName) is \(manifest.format ?? ""), which this pool does not read")
            }
            guard manifest.inputSize > 0, manifest.dimension > 0 else { throw .unreadable("\(fileName) has no sizes") }
            return manifest
        }
    }
}

extension CoreMLFaceEmbedder {
    /// An installed open face model, from the folder the converter wrote.
    public convenience init(folder: URL, units: MLComputeUnits = .cpuAndNeuralEngine) throws(FaceModelError) {
        let manifest = try FaceModel.Manifest.load(from: folder)
        do {
            try self.init(
                model: folder.appending(path: FaceModel.compiledModelName), source: manifest.id, revision: manifest.signature,
                inputSize: manifest.inputSize, dimension: manifest.dimension, units: units)
        } catch {
            throw .unreadable(error.localizedDescription)
        }
    }
}
