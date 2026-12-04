public import Foundation

/// A model that turns photos and text into comparable vectors. Pool's SigLIP 2 export is the
/// default. The rest are optional: open models Pool may not ship, which a host converts from the
/// author's weights, and models that run elsewhere.
public struct SearchModel: Sendable, Hashable {
    public let id: String
    public let name: String
    /// What it is good at, in one line.
    public let summary: String
    public let license: String
    public let licenseURL: URL?
    public let source: URL?
    public let runtime: Runtime
    /// Bumped when the converter's output changes, so vectors from an older conversion are re-made.
    public let revision: Int

    public init(id: String, name: String, summary: String, license: String, licenseURL: URL?, source: URL?, runtime: Runtime, revision: Int) {
        self.id = id
        self.name = name
        self.summary = summary
        self.license = license
        self.licenseURL = licenseURL
        self.source = source
        self.runtime = runtime
        self.revision = revision
    }

    @frozen public enum Runtime: Sendable, Hashable {
        /// Pool's own Core ML export, from its model manifest.
        case app
        /// Converted from the author's weights by the script of that name.
        case converted(String)
        /// Core ML files the person brought in the same layout.
        case folder
        /// Runs outside this package, which knows only the signature its vectors are stored under.
        case external(signature: String)
    }

    /// The signature of the vectors Pool's SigLIP 2 export makes: the engine's corpus signature.
    public static let siglip2Signature = [
        "siglip2_base_patch16_224_image_batch",
        "siglip2_base_patch16_224_image_batch",
        "siglip2_base_patch16_224_text",
        "sigLIPSentencePiece",
        "siglip2_tokenizer",
        "model",
        "no_tokenizer_merges",
        "no_tokenizer_merges_extension",
        "text_64",
        "image_224",
        "dimension_768",
        "openclip_vit_b_16_siglip2_webli",
        "gemma_sentencepiece_256000_64_attention_mask_canonicalize",
        "image_coreml_batch_rgb_0_255_mean_std_0_5",
        "photokit_short_side_224_fetch",
        "coreml_kmeans_palettized_8bit",
        "l2_normalized_768",
        "pool_local_search_siglip2_v2",
    ].joined(separator: "|")

    public static let siglip2 = SearchModel(
        id: "siglip2", name: "SigLIP 2 B/16 (Pool's export)",
        summary: "The default: multilingual, about 360 photos/s with three encoders on an M4 Pro (200 on the Neural Engine alone).",
        license: "Apache 2.0", licenseURL: URL(string: "https://huggingface.co/google/siglip2-base-patch16-224"),
        source: URL(string: "https://huggingface.co/google/siglip2-base-patch16-224"), runtime: .app, revision: 1,
    )

    /// The models that run on this device: the default and the ones converted from their authors' weights.
    public static let catalog: [SearchModel] = [
        siglip2,
        SearchModel(
            id: "siglip2-so400m-256", name: "SigLIP 2 So400m/16 at 256 (Google)",
            summary: "The default's larger sibling: the most accurate on screenshots, but about 60 photos/s on an M4 Pro, a sixth of the default.",
            license: "Apache 2.0", licenseURL: URL(string: "https://www.apache.org/licenses/LICENSE-2.0"),
            source: URL(string: "https://huggingface.co/timm/ViT-SO400M-16-SigLIP2-256"), runtime: .converted("siglip2.py"), revision: 1,
        ),
        SearchModel(
            id: "mobileclip2-s4", name: "MobileCLIP2-S4 (Apple)",
            summary: "Not recommended: on screenshots it scored well below the default (39% against 55%), and it takes English queries only.",
            license: "Apple Machine Learning Research Model License: research use only",
            licenseURL: URL(string: "https://huggingface.co/apple/MobileCLIP2-S4/blob/main/LICENSE"),
            source: URL(string: "https://huggingface.co/apple/MobileCLIP2-S4"), runtime: .converted("mobileclip2.py"), revision: 1,
        ),
        SearchModel(
            id: "metaclip2-b16", name: "MetaCLIP 2 worldwide B/16 (Meta)",
            summary: "Trained on 300+ languages: better than the default on screenshots at the same speed.",
            license: "CC BY-NC 4.0: non-commercial use only",
            licenseURL: URL(string: "https://creativecommons.org/licenses/by-nc/4.0/"),
            source: URL(string: "https://huggingface.co/facebook/metaclip-2-worldwide-b16"), runtime: .converted("metaclip2.py"), revision: 1,
        ),
    ]

    /// True for models whose Core ML files run from the models directory.
    public var runsFromFiles: Bool {
        switch runtime {
        case .converted, .folder: true
        case .app, .external: false
        }
    }

    public var isBuiltIn: Bool { runtime == .app }

    public var converter: String? {
        if case .converted(let script) = runtime { script } else { nil }
    }

    /// Vectors are stored per signature, so every model's stay in the index side by side.
    public var signature: String {
        switch runtime {
        case .app: Self.siglip2Signature
        case .converted, .folder: "\(id)|coreml|r\(revision)"
        case .external(let signature): signature
        }
    }

    public static let folderName = "Models"

    /// Where models live in the data folder `data`.
    public static func root(in data: URL) -> URL { data.appending(path: folderName) }
}
