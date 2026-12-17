import CoreGraphics
import Foundation
import PoolDownloads
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) @testable import PoolModelsCoreML
import Synchronization
import Testing

@Suite struct ConvertedModelTests {
    @Test func clipTokensKeepTheEndOfWordMarkerAndLowercase() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-clip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tokenizer = """
            {"model": {"type": "BPE", "unk_token": "<|endoftext|>", "end_of_word_suffix": "</w>",
              "vocab": {"d": 0, "o": 1, "g</w>": 2, "do": 3, "dog</w>": 4, "a</w>": 5, "s</w>": 6, "<|startoftext|>": 10, "<|endoftext|>": 11},
              "merges": [["d", "o"], ["do", "g</w>"]]},
             "post_processor": {"type": "RobertaProcessing", "sep": ["<|endoftext|>", 11], "cls": ["<|startoftext|>", 10]}}
            """
        try Data(tokenizer.utf8).write(to: folder.appending(path: "tokenizer.json"))
        let clip = try CLIPTokenizer(folder: folder)
        #expect(clip.encode("A  DOG") == [10, 5, 4, 11])
        // "dogs" has no merge for its ending, so it stays in pieces; an unknown symbol is the unknown id.
        #expect(clip.encode("dogs") == [10, 3, 11, 6, 11])
    }

    @Test func resizeWeightsAverageWhenShrinkingAndCopyAtTheSameSize() {
        let same = Pixels.taps(from: 4, to: 4, .bicubic)
        #expect(same.enumerated().allSatisfy { index, tap in abs(tap.weights[index - tap.start] - 1) < 1e-9 })
        let half = Pixels.taps(from: 4, to: 2, .bilinear)
        #expect(half.allSatisfy { abs($0.weights.reduce(0, +) - 1) < 1e-9 })
        #expect(half[0].start == 0 && half[0].weights.count == 3)
    }

    @Test func aGrayImageStaysGrayThroughCropAndResize() throws {
        let context = try #require(CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        context.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let image = try #require(context.makeImage())
        for crop in [ConvertedModel.Manifest.Crop.center, .squash] {
            var pixels = [Float](repeating: -1, count: 3 * 8 * 8)
            #expect(pixels.withUnsafeMutableBufferPointer { Pixels.pack(image, side: 8, crop: crop, resample: .bicubic, into: $0.baseAddress!) })
            #expect(pixels.allSatisfy { abs($0 - 128) <= 1 })
        }
    }

    @Test func aManifestOfANewerFormatIsRefusedAndOneWithoutAFormatIsVersionOne() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-manifest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var fields: [String: Any] = [
            "id": "mine", "imageSize": 224, "batchSize": 16, "dimension": 512, "contextLength": 77, "padTokenID": 0,
            "eosTokenID": 2, "attentionMask": false, "textPrefix": "", "crop": "center", "name": "My model",
        ]
        let file = folder.appending(path: ConvertedModel.Manifest.fileName)
        try JSONSerialization.data(withJSONObject: fields).write(to: file)
        let manifest = try ConvertedModel.Manifest.load(from: folder)
        #expect(manifest.name == "My model")
        #expect(manifest.format == nil)

        fields["format"] = "pool-model/2"
        try JSONSerialization.data(withJSONObject: fields).write(to: file)
        func reason(_ error: ModelError?) -> String? {
            if case .loadFailed(let reason)? = error { reason } else { nil }
        }
        let format = #expect(throws: ModelError.self) { try ConvertedModel.Manifest.load(from: folder) }
        #expect(reason(format)?.contains("pool-model/2") == true)

        // A file the manifest names is read: one outside the folder would be someone else's.
        fields["format"] = nil
        for name in ["../../secret", "/etc/hosts", "a//b"] {
            fields["sentencePiece"] = ["file": name, "offset": 0, "unknownTokenID": 0]
            try JSONSerialization.data(withJSONObject: fields).write(to: file)
            let outside = #expect(throws: ModelError.self) { try ConvertedModel.Manifest.load(from: folder) }
            #expect(reason(outside)?.contains("not a file inside the model's folder") == true, "\(name)")
        }
        fields["sentencePiece"] = ["file": "tokenizer/spiece.model", "offset": 0, "unknownTokenID": 0]
        try JSONSerialization.data(withJSONObject: fields).write(to: file)
        #expect(try ConvertedModel.Manifest.load(from: folder).sentencePiece?.file == "tokenizer/spiece.model")
    }

    /// A folder a person adds is read, not trusted: sizes of zero and a parity file a row short are refused, never trapped on.
    @Test func aManifestWithoutSizesOrAParityFileARowShortIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-manifest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fields: [String: Any] = [
            "id": "mine", "imageSize": 224, "batchSize": 16, "dimension": 512, "contextLength": 77, "padTokenID": 0,
            "eosTokenID": 2, "attentionMask": false, "textPrefix": "", "crop": "center",
        ]
        let file = folder.appending(path: ConvertedModel.Manifest.fileName)
        for size in ["imageSize", "batchSize", "dimension", "contextLength"] {
            var broken = fields
            broken[size] = 0
            try JSONSerialization.data(withJSONObject: broken).write(to: file)
            #expect(throws: ModelError.self, "\(size)") { try ConvertedModel.Manifest.load(from: folder) }
        }

        let parity = folder.appending(path: "parity.json")
        var rows: [String: Any] = [
            "texts": ["a dog", "a cat"], "inputIDs": [[1, 2]], "textEmbeddings": [[0.5], [0.5]], "images": [], "imageEmbeddings": [],
        ]
        try JSONSerialization.data(withJSONObject: rows).write(to: parity)
        #expect(throws: ModelError.self) { try ConvertedModel.Parity.load(from: folder, dimension: 1) }
        rows["inputIDs"] = [[1, 2], [3]]
        try JSONSerialization.data(withJSONObject: rows).write(to: parity)
        #expect(try ConvertedModel.Parity.load(from: folder, dimension: 1).texts.count == 2)
        // A vector of another length than the model's would trap where it is compared.
        #expect(throws: ModelError.self) { try ConvertedModel.Parity.load(from: folder, dimension: 2) }
    }

    /// Two texts asked at once while the text model loads share that load; one that failed is not kept.
    @Test func overlappingTextCallsShareOneLoad() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-text-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("""
            {"id": "mine", "imageSize": 224, "batchSize": 8, "dimension": 2, "contextLength": 8, "padTokenID": 0,
             "eosTokenID": 1, "attentionMask": false, "textPrefix": "", "crop": "center"}
            """.utf8).write(to: folder.appending(path: ConvertedModel.Manifest.fileName))
        let tokenizers = HeldTokenizers()
        let encoder = ConvertedModel.TextEncoder(
            folder: folder, manifest: try ConvertedModel.Manifest.load(from: folder), units: .cpu, useFastTokenizer: false, tokenizers: tokenizers)
        let first = Task { try await encoder.tokens(for: "a dog") }
        await tokenizers.asked(1)
        let second = Task { try await encoder.tokens(for: "a cat") }
        // The second call loads its own within this time, or it waits for the first's.
        for _ in 0 ..< 20 where tokenizers.loads < 2 { try await Task.sleep(for: .milliseconds(10)) }
        tokenizers.release()
        // This folder has no text model, so the shared load fails for both.
        await #expect(throws: ModelError.self) { try await first.value }
        await #expect(throws: ModelError.self) { try await second.value }
        #expect(tokenizers.loads == 1)
        await #expect(throws: ModelError.self) { try await encoder.tokens(for: "a bird") }
        #expect(tokenizers.loads == 2)
    }

    @Test func theModelsAreTheCompleteFoldersWhoseManifestNamesThem() throws {
        let data = FileManager.default.temporaryDirectory.appending(path: "pool-data-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        func folder(_ name: String, id: String, complete: Bool, revision: Int = 1) throws {
            let folder = SearchModel.root(in: data).appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("""
                {"id": "\(id)", "name": "\(name) \\u001b[31m", "revision": \(revision), "imageSize": 224, "batchSize": 8, "dimension": 2,
                 "contextLength": 64, "padTokenID": 0, "eosTokenID": 1, "attentionMask": false, "textPrefix": "", "crop": "center"}
                """.utf8).write(to: folder.appending(path: "pool-model.json"))
            if complete { try Data().write(to: folder.appending(path: ModelFolder.completeMark)) }
        }
        try folder("b-mine", id: "b-mine", complete: true, revision: 2)
        try folder("a-mine", id: "a-mine", complete: true)
        try folder("half", id: "half", complete: false)
        try folder("renamed", id: "other", complete: true)

        let models = ConvertedModel.models(in: data)
        #expect(models.map(\.id) == ["a-mine", "b-mine"])
        // The host decides how a name is shown; the manifest's text comes as written.
        #expect(models.first?.name == "a-mine \u{1B}[31m")
        #expect(models.map(\.signature) == ["a-mine|coreml|r1", "b-mine|coreml|r2"])
        #expect(models.allSatisfy { $0.runtime == .folder && $0.summary == "Added from a folder." && $0.license == "not stated" })
    }

    @Test func aReplacementDropsTheIncomingAndTheInstalledRevisions() throws {
        let data = FileManager.default.temporaryDirectory.appending(path: "pool-data-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        func manifest(in folder: URL, revision: Int) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("""
                {"id": "mine", "revision": \(revision), "imageSize": 224, "batchSize": 8, "dimension": 2, "contextLength": 64,
                 "padTokenID": 0, "eosTokenID": 1, "attentionMask": false, "textPrefix": "", "crop": "center"}
                """.utf8).write(to: folder.appending(path: "pool-model.json"))
        }
        let installed = SearchModel.root(in: data).appending(path: "mine")
        try manifest(in: installed, revision: 1)
        try Data().write(to: installed.appending(path: ModelFolder.completeMark))
        let incoming = data.appending(path: "incoming")
        try manifest(in: incoming, revision: 2)

        #expect(try ConvertedModel.Addition(folder: incoming, id: nil).replacedSignatures(in: data) == ["mine|coreml|r1", "mine|coreml|r2"])
        #expect(try ConvertedModel.Addition(folder: incoming, id: "Other").replacedSignatures(in: data) == ["other|coreml|r2"])
    }

    @Test func aModelFolderWithALinkInItIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "image.mlmodelc"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{}".utf8).write(to: folder.appending(path: "pool-model.json"))
        try ConvertedModel.requirePlainFiles(in: folder)

        try FileManager.default.createSymbolicLink(at: folder.appending(path: ".complete"), withDestinationURL: URL(filePath: "/etc/hosts"))
        #expect(throws: ModelError.invalidArgument(".complete in the model folder is a link or a special file; a model folder holds plain files only.")) {
            try ConvertedModel.requirePlainFiles(in: folder)
        }
    }
}

/// Tokenizers whose loads wait until the test releases them, counted.
private final class HeldTokenizers: TokenizerLoading {
    private struct Words: TextTokenizer {
        func encode(_ text: String) throws -> [Int] { text.split(separator: " ").map { _ in 2 } }
    }

    private let state = Mutex<(loads: Int, released: Bool, waiting: [CheckedContinuation<Void, Never>], watchers: [(Int, CheckedContinuation<Void, Never>)])>(
        (0, false, [], []))

    var loads: Int { state.withLock { $0.loads } }

    func sentencePiece(at file: URL) throws -> any TextTokenizer { Words() }

    func tokenizer(in folder: URL) async throws -> any TextTokenizer {
        await withCheckedContinuation { continuation in
            let (released, met) = state.withLock { state in
                state.loads += 1
                let met = state.watchers.filter { $0.0 <= state.loads }.map(\.1)
                state.watchers.removeAll { $0.0 <= state.loads }
                if !state.released { state.waiting.append(continuation) }
                return (state.released, met)
            }
            met.forEach { $0.resume() }
            if released { continuation.resume() }
        }
        return Words()
    }

    /// Returns once `count` loads have begun.
    func asked(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let met = state.withLock { state in
                if state.loads >= count { return true }
                state.watchers.append((count, continuation))
                return false
            }
            if met { continuation.resume() }
        }
    }

    func release() {
        state.withLock { state in
            state.released = true
            defer { state.waiting.removeAll() }
            return state.waiting
        }.forEach { $0.resume() }
    }
}
