internal import Accelerate
// One encoder, one model, one batch at a time.
@preconcurrency public import CoreML
public import Foundation
internal import ImageIO
@_spi(PoolCLI) internal import IndexingPipelineKit
internal import PoolDownloads
@_spi(PoolCLI) public import PoolModels
internal import Synchronization

/// A model converted from its author's weights, or brought as a folder in the same layout: Core ML
/// image and text models, the tokenizer, and `pool-model.json` saying how to feed them.
@_spi(PoolCLI) public final class ConvertedModel: Sendable {
    struct Manifest: Codable, Sendable {
        enum Crop: String, Codable, Sendable { case center, squash }
        enum TextCleaning: String, Codable, Sendable { case none, canonicalize }

        static let fileName = "pool-model.json"
        static let format = "pool-model/1"

        /// The layout's version; a manifest without one is version 1.
        var format: String?
        var id: String
        /// The description of a model added from a folder.
        var name: String?
        var summary: String?
        var license: String?
        /// Bumped by the folder's author when its vectors change, so the index re-embeds.
        var revision: Int?
        var imageSize: Int
        var batchSize: Int
        var dimension: Int
        var contextLength: Int
        var padTokenID: Int
        var eosTokenID: Int
        var attentionMask: Bool
        var textPrefix: String
        var crop: Crop
        var textCleaning: TextCleaning?
        /// The reference preprocessing's resize filter; bicubic when the manifest names none.
        var resample: Pixels.Resample?
        /// The model's SentencePiece file, when it has one: it loads in milliseconds where a large
        /// `tokenizer.json` takes most of a second (0.85 s for MetaCLIP 2's 900k pieces).
        var sentencePiece: SentencePiece?

        /// The token embedding table kept outside the text model, as Pool's SigLIP 2 export does:
        /// int8 rows with one scale each, memory-mapped, so a search reads a few rows instead of
        /// loading hundreds of megabytes into the model (MetaCLIP 2's table is 461 MB).
        var tokenTable: TokenTable?

        struct TokenTable: Codable, Sendable {
            var file: String
            var scales: String
            var width: Int
        }

        /// The Unigram vocabulary as a sorted table for `UnigramTokenizer`, with the ids the model's
        /// own tokenizer gives a set of test texts; used once an install has matched every one.
        var unigram: Unigram?

        struct Unigram: Codable, Sendable {
            var file: String
            var tests: String
            var bosTokenID: Int?
            var unknownTokenID: Int
        }

        struct SentencePiece: Codable, Sendable {
            var file: String
            /// Added to every piece id (XLM-R style vocabularies shift pieces by one).
            var offset: Int
            /// Prepended when the model wants one; `eosTokenID` is always appended.
            var bosTokenID: Int?
            /// The id for a piece SentencePiece does not know (its own id 0).
            var unknownTokenID: Int
        }

        /// open_clip's canonicalize, which SigLIP was trained with: underscores to spaces, no ASCII
        /// punctuation, lowercase, single spaces.
        func cleaned(_ text: String) -> String {
            guard textCleaning == .canonicalize else { return text }
            let spaced = text.replacingOccurrences(of: "_", with: " ")
            let kept = spaced.unicodeScalars.filter { !($0.isASCII && CharacterSet.punctuationCharacters.union(.symbols).contains($0)) }
            return String(String.UnicodeScalarView(kept)).lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        static func load(from folder: URL) throws(ModelError) -> Manifest {
            let manifest: Manifest
            do {
                manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appending(path: fileName)))
            } catch {
                throw .loadFailed("\(fileName) in \(folder.path): \(error.localizedDescription)")
            }
            guard manifest.format ?? format == format else {
                throw .loadFailed("\(folder.path) is in format \(manifest.format ?? ""); this pool reads \(format).")
            }
            // A folder a person adds is read, not trusted: a size of zero would trap where it is used.
            guard [manifest.imageSize, manifest.batchSize, manifest.dimension, manifest.contextLength].allSatisfy({ $0 > 0 }) else {
                throw .loadFailed("\(fileName) in \(folder.path) gives a size of zero or less.")
            }
            let named = [manifest.tokenTable?.file, manifest.tokenTable?.scales, manifest.unigram?.file, manifest.unigram?.tests, manifest.sentencePiece?.file]
            if let outside = named.compactMap(\.self).first(where: { !staysInside($0) }) {
                throw .loadFailed("\(fileName) in \(folder.path) names \(outside), which is not a file inside the model's folder.")
            }
            return manifest
        }

        /// A file name from a manifest is a path under the model's folder, never one that leaves it.
        static func staysInside(_ name: String) -> Bool {
            !name.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == ".." }
        }
    }

    let manifest: Manifest
    let folder: URL
    let engines: Engines?
    let tokenizers: (any TokenizerLoading)?
    private let text: TextEncoder

    /// The compute units that ran this model fastest on the device that calibrated it. The best
    /// differs by model: on a Mac, MobileCLIP2's text model answers a fresh process in 0.02 s on the
    /// Neural Engine and 0.14 s on the GPU; MetaCLIP 2's takes 0.19 s on the GPU and 0.49 s on the Neural Engine.
    public struct Engines: Codable, Sendable {
        public var device: String
        /// For one query in a fresh process: load plus first prediction.
        public var text: ComputeUnits
        /// Indexing encoders in order: the first takes this, a second the next.
        public var image: [ComputeUnits]
        /// What was measured: seconds for `text.*`, photos per second for `image.*`.
        public var measured: [String: Double]
        /// The table-backed tokenizer matched the model's own on every test text, so it is used.
        public var fastTokenizer: Bool?

        static func load(from folder: URL) -> Engines? {
            try? JSONDecoder().decode(Engines.self, from: Data(contentsOf: folder.appending(path: "engines.json")))
        }
    }

    /// Seconds to load the text side on `units` and answer one query. The Neural Engine compiles a
    /// model the first time it loads it (up to minutes), which this also gets out of the way.
    public func timeTextQuery(on units: ComputeUnits) async throws(ModelError) -> Double {
        let start = ContinuousClock.now
        _ = try await TextEncoder(folder: folder, manifest: manifest, units: units, useFastTokenizer: engines?.fastTokenizer == true, tokenizers: tokenizers)
            .embed("a dog on a beach")
        return (ContinuousClock.now - start).seconds
    }

    /// Times each engine and records the fastest in `engines.json`, under the name of the `device`.
    /// Only a host that can start processes asks for it: `freshQuery` times one text query in a new
    /// process, because a second load in the same process reuses what the first mapped. Its failures
    /// are the host's own; `failure` turns this model's into them.
    public func calibrate<Failure: Error>(
        device: String, freshQuery: @Sendable (ComputeUnits) async throws(Failure) -> Double, progress: @Sendable (String) -> Void,
        failure: (ModelError) -> Failure,
    ) async throws(Failure) -> Engines {
        func model<Value>(_ body: () async throws(ModelError) -> Value) async throws(Failure) -> Value {
            do throws(ModelError) { return try await body() } catch { throw failure(error) }
        }
        var measured = [String: Double]()
        let fastTokenizer = try await model { () async throws(ModelError) in try await fastTokenizerMatches(progress: progress) }
        // Written before the timings, so the processes they start already use the tokenizer that was chosen.
        try await model { () async throws(ModelError) in
            try write(Engines(device: device, text: .gpu, image: [.neuralEngine, .gpu], measured: [:], fastTokenizer: fastTokenizer))
        }
        for units in [ComputeUnits.cpu, .gpu, .neuralEngine] {
            progress("timing text queries on \(units.name)")
            // The first run pays one-time compiles; the second is what every later search costs.
            _ = try await freshQuery(units)
            measured["text.\(units.rawValue)"] = try await freshQuery(units)
        }
        measured.merge(try await model { () async throws(ModelError) in try await timePhotos(progress: progress) }) { $1 }
        func best(_ prefix: String, _ choices: [ComputeUnits], fastestFirst: (Double, Double) -> Bool) -> [ComputeUnits] {
            choices.sorted { fastestFirst(measured["\(prefix).\($0.rawValue)"] ?? 0, measured["\(prefix).\($1.rawValue)"] ?? 0) }
        }
        let engines = Engines(
            device: device,
            text: best("text", [.cpu, .gpu, .neuralEngine], fastestFirst: <)[0],
            image: best("image", [.neuralEngine, .gpu], fastestFirst: >),
            measured: measured, fastTokenizer: fastTokenizer,
        )
        try await model { () async throws(ModelError) in try write(engines) }
        return engines
    }

    /// Photos per second on the Neural Engine and on the GPU, as `image.<units>`.
    private func timePhotos(progress: @Sendable (String) -> Void) async throws(ModelError) -> [String: Double] {
        let side = manifest.imageSize
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ), let image = context.makeImage() else { throw .unwritable("Could not make a test image") }
        let batch = [CGImage](repeating: image, count: manifest.batchSize)
        var measured = [String: Double]()
        for units in [ComputeUnits.neuralEngine, .gpu] {
            progress("timing photos on \(units.name)")
            let encoder = try await imageEncoder(units: units.coreML)
            _ = try await encoder.embed(batch)
            let start = ContinuousClock.now
            if Task.isCancelled { throw .cancelled }
            for _ in 0..<8 { _ = try await encoder.embed(batch) }
            measured["image.\(units.rawValue)"] = Double(8 * batch.count) / (ContinuousClock.now - start).seconds
        }
        return measured
    }

    private func write(_ engines: Engines) throws(ModelError) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(engines).write(to: folder.appending(path: "engines.json"), options: .atomic)
        } catch {
            throw .unwritable(error.localizedDescription)
        }
    }

    /// True when the table-backed tokenizer gives the model's own ids for every test text. Nil when
    /// the model has none.
    private func fastTokenizerMatches(progress: @Sendable (String) -> Void) async throws(ModelError) -> Bool? {
        guard let unigram = manifest.unigram else { return nil }
        struct Test: Decodable { let text: String; let ids: [Int] }
        progress("checking the fast tokenizer against the model's own")
        do {
            let tests = try JSONDecoder().decode([Test].self, from: Data(contentsOf: folder.appending(path: unigram.tests)))
            let fast = TextEncoder(folder: folder, manifest: manifest, units: .cpu, useFastTokenizer: true, tokenizers: tokenizers)
            for test in tests where try await fast.rawTokens(for: test.text) != test.ids {
                progress("the fast tokenizer differs on \"\(test.text)\"; keeping the model's own")
                return false
            }
            return !tests.isEmpty
        } catch {
            throw ModelError(loading: error) == .cancelled ? .cancelled : .loadFailed("tokenizer tests: \(error.localizedDescription)")
        }
    }

    /// The model in `folder`. `tokenizers` reads the tokenizers this package does not; without it, a
    /// model that needs one fails at its first text.
    public init(folder: URL, tokenizers: (any TokenizerLoading)?) throws(ModelError) {
        self.folder = folder
        self.tokenizers = tokenizers
        manifest = try Manifest.load(from: folder)
        engines = Engines.load(from: folder)
        // Text runs on the GPU until a calibration measured this device; that default was measured on a Mac.
        text = TextEncoder(
            folder: folder, manifest: manifest, units: engines?.text ?? .gpu, useFastTokenizer: engines?.fastTokenizer == true, tokenizers: tokenizers)
    }

    /// How this install compares with what the converter measured in PyTorch (`parity.json`).
    public struct SelfCheck: Sendable, Encodable {
        /// Swift's token ids equal the model's own tokenizer's, for every check text.
        public let tokensMatch: Bool
        /// Lowest cosine between Swift's text vectors and PyTorch's.
        public let textCosine: Float
        /// The same for the check photos, through Swift's own crop and resize; nil when they are not in the folder.
        public let imageCosine: Float?
        /// The first text whose ids differ, with both versions' leading ids.
        public let tokenMismatch: String?

        public var passes: Bool { tokensMatch && textCosine >= 0.99 && (imageCosine ?? 1) >= 0.95 }
    }

    struct Parity: Decodable {
        let texts: [String]
        let inputIDs: [[Int]]
        let textEmbeddings: [[Float]]
        let images: [String]
        let imageEmbeddings: [[Float]]

        static func load(from folder: URL, dimension: Int) throws(ModelError) -> Parity {
            let parity: Parity
            do {
                parity = try JSONDecoder().decode(Parity.self, from: Data(contentsOf: folder.appending(path: "parity.json")))
            } catch {
                throw .loadFailed("parity.json in \(folder.path): \(error.localizedDescription)")
            }
            guard parity.inputIDs.count == parity.texts.count, parity.textEmbeddings.count == parity.texts.count,
                parity.imageEmbeddings.count == parity.images.count,
                (parity.textEmbeddings + parity.imageEmbeddings).allSatisfy({ $0.count == dimension }) else {
                throw .loadFailed("parity.json in \(folder.path) does not give one vector of \(dimension) for each text and image.")
            }
            return parity
        }
    }

    /// Checks the tokenizer and preprocessing against what the converter measured (`parity.json`).
    public func selfCheck() async throws(ModelError) -> SelfCheck {
        let parity = try Parity.load(from: folder, dimension: manifest.dimension)
        var tokensMatch = true, textCosine: Float = 1
        var tokenMismatch: String?
        for (index, sample) in parity.texts.enumerated() {
            let ids = try await text.tokens(for: sample)
            if ids != parity.inputIDs[index] {
                tokensMatch = false
                tokenMismatch = tokenMismatch ?? "\"\(sample)\": expected \(parity.inputIDs[index].prefix(12)), got \(ids.prefix(12))"
            }
            textCosine = min(textCosine, Self.cosine(try await text.embed(sample), parity.textEmbeddings[index]))
        }
        if let outside = parity.images.first(where: { !Manifest.staysInside($0) }) {
            throw .loadFailed("parity.json in \(folder.path) names \(outside), which is not a file inside the model's folder.")
        }
        let images = parity.images.map { name -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(folder.appending(path: name) as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        var imageCosine: Float?
        if !images.isEmpty, !images.contains(where: { $0 == nil }) {
            // The CPU in full precision: this checks preprocessing, not the Neural Engine's rounding.
            let vectors = try await imageEncoder(units: .cpuOnly).embed(images.compactMap { $0 })
            imageCosine = zip(vectors, parity.imageEmbeddings).map { vector, expected in
                vector.map { Self.cosine($0, expected) } ?? 0
            }.min()
        }
        return SelfCheck(tokensMatch: tokensMatch, textCosine: textCosine, imageCosine: imageCosine, tokenMismatch: tokenMismatch)
    }

    /// 0 when either vector is all zeros.
    static func cosine(_ first: [Float], _ second: [Float]) -> Float {
        let norms = sqrt(vDSP.sumOfSquares(first) * vDSP.sumOfSquares(second))
        return norms > 0 ? vDSP.dot(first, second) / norms : 0
    }

    func imageEncoder(units: MLComputeUnits) async throws(ModelError) -> ImageEncoder {
        let url = folder.appending(path: "image.mlmodelc")
        do {
            let model = try await CoreMLModelConfiguration.load(computeUnits: units) {
                try await MLModel.load(contentsOf: url, configuration: $0)
            }
            return ImageEncoder(model: model, manifest: manifest)
        } catch {
            throw ModelError(loading: error)
        }
    }

    func embed(text value: String) async throws(ModelError) -> [Float] {
        try await text.embed(value)
    }

    final class ImageEncoder: ImageEncoding {
        let model: MLModel
        let manifest: Manifest
        var batchSize: Int { manifest.batchSize }

        init(model: MLModel, manifest: Manifest) {
            self.model = model
            self.manifest = manifest
        }

        func embed(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            var vectors = [[Float]?]()
            for start in stride(from: 0, to: images.count, by: batchSize) {
                vectors += try await embedBatch(Array(images[start..<min(start + batchSize, images.count)]))
            }
            return vectors
        }

        private func embedBatch(_ images: [CGImage]) async throws(ModelError) -> [[Float]?] {
            let side = manifest.imageSize
            let plane = side * side
            do {
                let pixels = try MLMultiArray(shape: [NSNumber(value: batchSize), 3, NSNumber(value: side), NSNumber(value: side)], dataType: .float32)
                let packed = Mutex([Bool](repeating: false, count: images.count))
                let manifest = manifest
                pixels.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
                    buffer.update(repeating: 0)
                    // Each photo fills its own slice, so the batch packs on every core at once.
                    let base = UInt(bitPattern: buffer.baseAddress!)
                    DispatchQueue.concurrentPerform(iterations: images.count) { index in
                        let slice = UnsafeMutablePointer<Float>(bitPattern: base)! + index * 3 * plane
                        let ok = Pixels.pack(images[index], side: side, crop: manifest.crop, resample: manifest.resample ?? .bicubic, into: slice)
                        packed.withLock { $0[index] = ok }
                    }
                }
                let packedFlags = packed.withLock { $0 }
                let output = try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["pixels": MLFeatureValue(multiArray: pixels)]))
                guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue else {
                    throw ModelError.loadFailed("the image model has no embedding output")
                }
                let rows = MLShapedArray<Float>(converting: embedding)
                return images.indices.map { index in
                    packedFlags[index] ? Array(rows[index].scalars) : nil
                }
            } catch {
                throw ModelError(loading: error)
            }
        }
    }

    /// The text model and tokenizer, loaded on first use: most commands never embed text.
    actor TextEncoder {
        let folder: URL
        let manifest: Manifest
        let units: ComputeUnits
        let useFastTokenizer: Bool
        let tokenizers: (any TokenizerLoading)?
        /// The load every call shares, from its start: calls that overlap it wait for it. Dropped when it fails, so the next call loads again.
        private var loading: Task<Loaded, any Error>?

        private struct Loaded {
            let model: MLModel
            let tokenize: @Sendable (String) throws -> [Int]
            /// Memory-mapped int8 rows and their scales, when the manifest keeps the table outside the model.
            let table: (rows: Data, scales: Data, width: Int)?
        }

        init(folder: URL, manifest: Manifest, units: ComputeUnits, useFastTokenizer: Bool, tokenizers: (any TokenizerLoading)?) {
            self.folder = folder
            self.manifest = manifest
            self.units = units
            self.useFastTokenizer = useFastTokenizer
            self.tokenizers = tokenizers
        }

        /// The ids without padding, for comparing tokenizers.
        func rawTokens(for text: String) async throws -> [Int] {
            try await load().tokenize(manifest.textPrefix + manifest.cleaned(text))
        }

        /// The ids the model sees: truncated keeping the end token, padded to the context length.
        func tokens(for text: String) async throws(ModelError) -> [Int] {
            do {
                return Self.padded(try await load().tokenize(manifest.textPrefix + manifest.cleaned(text)), manifest: manifest).ids
            } catch {
                throw ModelError(loading: error)
            }
        }

        private static func padded(_ encoded: [Int], manifest: Manifest) -> (ids: [Int], real: Int) {
            let length = manifest.contextLength
            var ids = encoded
            if ids.count > length { ids = Array(ids.prefix(length - 1)) + [manifest.eosTokenID] }
            let real = ids.count
            return (ids + Array(repeating: manifest.padTokenID, count: length - real), real)
        }

        func embed(_ text: String) async throws(ModelError) -> [Float] {
            do {
                let loaded = try await load()
                let model = loaded.model
                let length = manifest.contextLength
                let (ids, real) = Self.padded(try loaded.tokenize(manifest.textPrefix + manifest.cleaned(text)), manifest: manifest)
                var inputs = [String: MLFeatureValue]()
                let names = model.modelDescription.inputDescriptionsByName
                if names["input_ids"] != nil { inputs["input_ids"] = MLFeatureValue(multiArray: try Self.int32Array(ids)) }
                if let table = loaded.table {
                    inputs["inputs_embeds"] = MLFeatureValue(multiArray: try Self.embeddings(for: ids, in: table))
                }
                if manifest.attentionMask {
                    inputs["attention_mask"] = MLFeatureValue(multiArray: try Self.int32Array((0..<length).map { $0 < real ? 1 : 0 }))
                }
                let output = try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
                guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue else {
                    throw ModelError.loadFailed("the text model has no embedding output")
                }
                return MLShapedArray<Float>(converting: embedding).scalars
            } catch {
                throw ModelError(loading: error)
            }
        }

        /// Each token's row, widened from int8 by its scale, as `[1, tokens, width]`.
        private static func embeddings(for ids: [Int], in table: (rows: Data, scales: Data, width: Int)) throws -> MLMultiArray {
            let width = table.width
            let array = try MLMultiArray(shape: [1, NSNumber(value: ids.count), NSNumber(value: width)], dataType: .float32)
            array.withUnsafeMutableBufferPointer(ofType: Float.self) { output, _ in
                table.rows.withUnsafeBytes { (rows: UnsafeRawBufferPointer) in
                    table.scales.withUnsafeBytes { (scales: UnsafeRawBufferPointer) in
                        let bytes = rows.bindMemory(to: Int8.self), scale = scales.bindMemory(to: Float.self)
                        for (position, id) in ids.enumerated() {
                            guard id >= 0, id < scale.count, (id + 1) * width <= bytes.count else { continue }
                            for column in 0..<width {
                                output[position * width + column] = Float(bytes[id * width + column]) * scale[id]
                            }
                        }
                    }
                }
            }
            return array
        }

        private func load() async throws -> Loaded {
            if let loading { return try await loading.value }
            let task = Task { try await made() }
            loading = task
            do {
                return try await task.value
            } catch {
                if loading == task { loading = nil }
                throw error
            }
        }

        private func made() async throws -> Loaded {
            let url = folder.appending(path: "text.mlmodelc")
            async let model = CoreMLModelConfiguration.load(computeUnits: units.coreML) {
                try await MLModel.load(contentsOf: url, configuration: $0)
            }
            let tokenize: @Sendable (String) throws -> [Int]
            if useFastTokenizer, let unigram = manifest.unigram {
                let tokenizer = try UnigramTokenizer(
                    file: folder.appending(path: unigram.file), start: unigram.bosTokenID, end: manifest.eosTokenID, unknown: unigram.unknownTokenID)
                tokenize = { tokenizer.encode($0) }
            } else if let pieces = manifest.sentencePiece {
                let processor = try requireTokenizers().sentencePiece(at: folder.appending(path: pieces.file))
                let end = manifest.eosTokenID
                tokenize = { text in
                    let ids = try processor.encode(text).map { $0 == 0 ? pieces.unknownTokenID : $0 + pieces.offset }
                    return (pieces.bosTokenID.map { [$0] } ?? []) + ids + [end]
                }
            } else if Self.tokenizerClass(in: folder) == "CLIPTokenizer" {
                let tokenizer = try CLIPTokenizer(folder: folder)
                tokenize = { tokenizer.encode($0) }
            } else {
                let tokenizer = try await requireTokenizers().tokenizer(in: folder)
                tokenize = { try tokenizer.encode($0) }
            }
            var table: (rows: Data, scales: Data, width: Int)?
            if let external = manifest.tokenTable {
                table = (
                    try Data(contentsOf: folder.appending(path: external.file), options: .alwaysMapped),
                    try Data(contentsOf: folder.appending(path: external.scales), options: .alwaysMapped),
                    external.width,
                )
            }
            return Loaded(model: try await model, tokenize: tokenize, table: table)
        }

        private func requireTokenizers() throws(ModelError) -> any TokenizerLoading {
            guard let tokenizers else { throw .loadFailed("\(folder.path) needs a tokenizer this host does not read") }
            return tokenizers
        }

        private static func tokenizerClass(in folder: URL) -> String? {
            struct Config: Decodable { let tokenizer_class: String? }
            return (try? JSONDecoder().decode(Config.self, from: Data(contentsOf: folder.appending(path: "tokenizer_config.json"))))?.tokenizer_class
        }

        private static func int32Array(_ values: [Int]) throws -> MLMultiArray {
            let array = try MLMultiArray(shape: [1, NSNumber(value: values.count)], dataType: .int32)
            array.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, _ in
                for (index, value) in values.enumerated() { buffer[index] = Int32(value) }
            }
            return array
        }
    }
}

extension ConvertedModel {
    /// The models among the models in the data folder `data` that their folders describe: every
    /// complete install whose manifest names its own folder.
    public static func models(in data: URL) -> [SearchModel] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: SearchModel.root(in: data), includingPropertiesForKeys: nil)) ?? []
        return folders.sorted { $0.path < $1.path }.compactMap { folder in
            guard FileManager.default.fileExists(atPath: folder.appending(path: ModelFolder.completeMark).path),
                  let manifest = try? Manifest.load(from: folder), manifest.id == folder.lastPathComponent else { return nil }
            return SearchModel(manifest: manifest)
        }
    }

    /// A model folder on its way in, under the id it will be listed as.
    public struct Addition: Sendable {
        let source: URL
        let manifest: Manifest

        /// `id` renames the folder's model; ids are lowercase.
        public init(folder: URL, id: String?) throws(ModelError) {
            var manifest = try Manifest.load(from: folder)
            manifest.id = (id ?? manifest.id).lowercased()
            source = folder
            self.manifest = manifest
        }

        public var id: String { manifest.id }
        public var model: SearchModel { SearchModel(manifest: manifest) }

        /// The vectors replacing the model installed under this id in the data folder `data` drops:
        /// the new files' signature, and the installed files' when their revision differs.
        public func replacedSignatures(in data: URL) -> [String] {
            Set([model.signature] + ConvertedModel.models(in: data).filter { $0.id == id }.map(\.signature)).sorted()
        }

        /// Copies the folder into `partial`, with the manifest under its id.
        public func copy(to partial: URL) throws(ModelError) {
            do {
                try FileManager.default.removeItem(at: partial)
                try FileManager.default.copyItem(at: source, to: partial)
                try ConvertedModel.requirePlainFiles(in: partial)
                try JSONEncoder().encode(manifest).write(to: partial.appending(path: Manifest.fileName), options: .atomic)
            } catch let error as ModelError {
                throw error
            } catch {
                throw .unwritable(error.localizedDescription)
            }
        }
    }

    /// A link copies as a link: one named `.complete` or `pool-model.json` would make the install's
    /// own writes land wherever it points, and a linked model file is read from outside the folder.
    static func requirePlainFiles(in folder: URL) throws {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let file = folder.appending(path: path)
            let values = try file.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true else {
                throw ModelError.invalidArgument("\(file.lastPathComponent) in the model folder is a link or a special file; a model folder holds plain files only.")
            }
        }
    }

    /// Compiles the Core ML packages in a filled install folder, then checks the result against the
    /// original model when the folder has `parity.json`.
    public static func prepare(_ partial: URL, tokenizers: (any TokenizerLoading)?, progress: (String) -> Void) async throws(ModelError) {
        let fileManager = FileManager.default
        for name in ["image", "text"] where !fileManager.fileExists(atPath: partial.appending(path: "\(name).mlmodelc").path) {
            let package = partial.appending(path: "\(name).mlpackage")
            guard fileManager.fileExists(atPath: package.path) else { throw .conversionFailed("there is no \(name).mlpackage or \(name).mlmodelc") }
            progress("compiling \(name) model")
            do {
                let compiled = try await MLModel.compileModel(at: package)
                try fileManager.moveItem(at: compiled, to: partial.appending(path: "\(name).mlmodelc"))
                try fileManager.removeItem(at: package)
            } catch {
                throw .conversionFailed("compiling \(name).mlpackage: \(error.localizedDescription)")
            }
        }
        if fileManager.fileExists(atPath: partial.appending(path: "parity.json").path) {
            progress("checking the install against the original model")
            let check = try await ConvertedModel(folder: partial, tokenizers: tokenizers).selfCheck()
            guard check.passes else {
                throw .conversionFailed(
                    "the install does not match the original model (tokens match: \(check.tokensMatch), text \(check.textCosine), photos \(check.imageCosine.map { "\($0)" } ?? "unchecked"))")
            }
        } else {
            progress("no parity.json: the model is not checked against its original")
        }
    }
}

extension SearchModel {
    /// A model added from a folder is described by its own manifest.
    fileprivate init(manifest: ConvertedModel.Manifest) {
        self.init(
            id: manifest.id, name: manifest.name ?? manifest.id, summary: manifest.summary ?? "Added from a folder.",
            license: manifest.license ?? "not stated", licenseURL: nil, source: nil, runtime: .folder, revision: manifest.revision ?? 1,
        )
    }
}

extension ComputeUnits {
    public var coreML: MLComputeUnits {
        switch self {
        case .all: .all
        case .neuralEngine: .cpuAndNeuralEngine
        case .gpu: .cpuAndGPU
        case .cpu: .cpuOnly
        }
    }
}

/// RGB planes of 0–255 floats, the input every converted image model takes.
enum Pixels {
    /// The resize filter a model was trained with. These models are sensitive to it: MetaCLIP 2's
    /// vectors keep cosine 0.998 with its own bicubic but drop to 0.90 through CoreGraphics' resize.
    enum Resample: String, Codable, Sendable {
        case bicubic, bilinear

        var support: Double { self == .bicubic ? 2 : 1 }

        func weight(_ distance: Double) -> Double {
            let x = abs(distance)
            switch self {
            case .bilinear:
                return x < 1 ? 1 - x : 0
            case .bicubic:
                let a = -0.5
                if x < 1 { return ((a + 2) * x - (a + 3)) * x * x + 1 }
                if x < 2 { return (((x - 5) * x + 8) * x - 4) * a }
                return 0
            }
        }
    }

    static func pack(
        _ image: CGImage, side: Int, crop: ConvertedModel.Manifest.Crop, resample: Resample,
        into destination: UnsafeMutablePointer<Float>,
    ) -> Bool {
        var source = image
        if crop == .center {
            let edge = min(image.width, image.height)
            let rect = CGRect(x: (image.width - edge) / 2, y: (image.height - edge) / 2, width: edge, height: edge)
            guard let cropped = image.cropping(to: rect) else { return false }
            source = cropped
        }
        let width = source.width, height = source.height
        guard width > 0, height > 0 else { return false }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue,
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }

        // Pillow's resize: a horizontal then a vertical pass, each rounded to 8 bits, with the
        // filter widened by the downscale factor so it averages instead of skipping pixels.
        let columns = taps(from: width, to: side, resample)
        var rows = [UInt8](repeating: 0, count: side * height * 3)
        bytes.withUnsafeBufferPointer { input in
            rows.withUnsafeMutableBufferPointer { output in
                for y in 0..<height {
                    for (x, tap) in columns.enumerated() {
                        var red: Float = 0, green: Float = 0, blue: Float = 0
                        var pixel = (y * width + tap.start) * 4
                        for weight in tap.weights {
                            red += weight * Float(input[pixel])
                            green += weight * Float(input[pixel + 1])
                            blue += weight * Float(input[pixel + 2])
                            pixel += 4
                        }
                        let target = (y * side + x) * 3
                        output[target] = UInt8(min(255, max(0, red.rounded())))
                        output[target + 1] = UInt8(min(255, max(0, green.rounded())))
                        output[target + 2] = UInt8(min(255, max(0, blue.rounded())))
                    }
                }
            }
        }
        let lines = taps(from: height, to: side, resample)
        let plane = side * side
        rows.withUnsafeBufferPointer { input in
            for (y, tap) in lines.enumerated() {
                for x in 0..<side {
                    var red: Float = 0, green: Float = 0, blue: Float = 0
                    var pixel = (tap.start * side + x) * 3
                    for weight in tap.weights {
                        red += weight * Float(input[pixel])
                        green += weight * Float(input[pixel + 1])
                        blue += weight * Float(input[pixel + 2])
                        pixel += side * 3
                    }
                    let target = y * side + x
                    destination[target] = min(255, max(0, red.rounded()))
                    destination[plane + target] = min(255, max(0, green.rounded()))
                    destination[2 * plane + target] = min(255, max(0, blue.rounded()))
                }
            }
        }
        return true
    }

    /// For each output position, the first input position it reads and the normalized weights.
    static func taps(from input: Int, to output: Int, _ resample: Resample) -> [(start: Int, weights: [Float])] {
        let scale = Double(input) / Double(output)
        let filterScale = max(scale, 1)
        let support = resample.support * filterScale
        return (0..<output).map { position in
            let center = (Double(position) + 0.5) * scale
            let start = max(0, Int(center - support + 0.5))
            let end = min(input, Int(center + support + 0.5))
            var weights = (start..<end).map { resample.weight((Double($0) - center + 0.5) / filterScale) }
            let total = weights.reduce(0, +)
            if total != 0 { weights = weights.map { $0 / total } }
            return (start, weights.map(Float.init))
        }
    }
}

extension Duration {
    fileprivate var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
