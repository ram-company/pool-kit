import Foundation
import PoolFaces
@testable import PoolFacesCoreML
import Testing

@Suite struct FaceModelTests {
    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "poolkit-face-model-\(UUID().uuidString)")
    }

    @Test func aModelIsInstalledWhereItsFolderHoldsTheCompletionMark() throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(FaceModel.catalog.map(\.id) == ["sface", "auraface"])
        let model = FaceModel.sface
        #expect(model.directory(in: root) == root.appending(path: "FaceModels/sface"))
        try FileManager.default.createDirectory(at: model.directory(in: root), withIntermediateDirectories: true)
        #expect(!model.isInstalled(in: root))
        try Data().write(to: model.directory(in: root).appending(path: FaceModel.completeMark))
        #expect(model.isInstalled(in: root))
        #expect(!FaceModel.auraface.isInstalled(in: root))
    }

    @Test func aManifestThatCannotBeReadSaysWhy() throws {
        let folder = temporaryFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: FaceModel.Manifest.fileName)
        func failure() -> FaceModelError? {
            do throws(FaceModelError) { _ = try FaceModel.Manifest.load(from: folder) } catch { return error }
            return nil
        }
        guard case .unreadable(let missing) = failure() else { Issue.record("a missing manifest was read"); return }
        #expect(missing.hasPrefix("pool-face-model.json: "))
        try Data(#"{"format": "pool-face-model/9", "id": "sface", "inputSize": 112, "dimension": 128}"#.utf8).write(to: file)
        #expect(failure() == .unreadable("pool-face-model.json is pool-face-model/9, which this pool does not read"))
        try Data(#"{"id": "sface", "inputSize": 112, "dimension": 0}"#.utf8).write(to: file)
        #expect(failure() == .unreadable("pool-face-model.json has no sizes"))
        try Data(#"{"format": "pool-face-model/1", "id": "sface", "inputSize": 112, "dimension": 128}"#.utf8).write(to: file)
        #expect(failure() == nil)
    }

    @Test func theSignatureChangesWithWhatTheVectorsAreMadeFrom() throws {
        let plain = FaceModel.Manifest(id: "sface", inputSize: 112, dimension: 128)
        #expect(plain.signature == "r1|float16|")
        let pinned = FaceModel.Manifest(id: "sface", revision: 2, hubRevision: "0123456789abcdef", inputSize: 112, dimension: 128, weights: "palettized8")
        #expect(pinned.signature == "r2|palettized8|0123456789ab")
    }

    @Test func aModelThatCoreMLRefusesIsUnreadable() throws {
        let folder = temporaryFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"id": "sface", "inputSize": 112, "dimension": 128}"#.utf8).write(to: folder.appending(path: FaceModel.Manifest.fileName))
        #expect {
            _ = try CoreMLFaceEmbedder(folder: folder)
        } throws: { error in
            if case .unreadable = error as? FaceModelError { true } else { false }
        }
    }
}
