// swift-tools-version: 6.2

import PackageDescription

/// The engine's settings, the same in every host: the Pool app builds the engine from this package.
let engineSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

/// Every target but the engine: the settings the `pool` command-line tool's targets use.
let strict: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .treatWarning("ExplicitSendable", as: .error),
    .treatWarning("UnusedImportAccess", as: .error),
]

let package = Package(
    name: "PoolKit",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
        .visionOS(.v2),
    ],
    products: [
        // The on-device engine, shared with the Pool app.
        .library(name: "SearchEngineKit", targets: ["SearchEngineKit"]),
        .library(name: "IndexingPipelineKit", targets: ["IndexingPipelineKit"]),
        // Where photos come from: the interface, a folder of files, and a fake for tests and previews.
        .library(name: "PoolSources", targets: ["PoolSources"]),
        .library(name: "PoolFolderSource", targets: ["PoolFolderSource"]),
        .library(name: "PoolSourcesTesting", targets: ["PoolSourcesTesting"]),
        // The Apple Photos source on PhotoKit, and the seam it reads undocumented macOS interfaces through.
        .library(name: "PoolPhotoLibrary", targets: ["PoolPhotoLibrary"]),
        .library(name: "PoolPhotoLibraryInternals", targets: ["PoolPhotoLibraryInternals"]),
        // Faces: the interface, Vision's face reader, the open model on Core ML, grouping faces into
        // people, and fakes for tests.
        .library(name: "PoolFaces", targets: ["PoolFaces"]),
        .library(name: "PoolFacesVision", targets: ["PoolFacesVision"]),
        .library(name: "PoolFacesCoreML", targets: ["PoolFacesCoreML"]),
        .library(name: "PoolFaceGrouping", targets: ["PoolFaceGrouping"]),
        .library(name: "PoolFacesTesting", targets: ["PoolFacesTesting"]),
        // People: the interface with the record's rules, the record as a JSON file, and in-memory stores for tests.
        .library(name: "PoolPeople", targets: ["PoolPeople"]),
        .library(name: "PoolPeopleFile", targets: ["PoolPeopleFile"]),
        .library(name: "PoolPeopleTesting", targets: ["PoolPeopleTesting"]),
        // Thumbnails kept in memory and in one file, for every source.
        .library(name: "PoolThumbnailsFile", targets: ["PoolThumbnailsFile"]),
        // Search: the query and its filters, regions, the values a search returns and what it reads, and what a search text
        // may mean; ranking by a scan of the vectors; reading a search text by rules; an in-memory index for tests.
        .library(name: "PoolSearch", targets: ["PoolSearch"]),
        .library(name: "PoolSearchScan", targets: ["PoolSearchScan"]),
        .library(name: "PoolSearchGrammar", targets: ["PoolSearchGrammar"]),
        .library(name: "PoolSearchTesting", targets: ["PoolSearchTesting"]),
        // Downloads: the interface with the checksum and the staging of model folders, the adopter on URLSession, and a canned downloader for tests.
        .library(name: "PoolDownloads", targets: ["PoolDownloads"]),
        .library(name: "PoolDownloadsURLSession", targets: ["PoolDownloadsURLSession"]),
        .library(name: "PoolDownloadsTesting", targets: ["PoolDownloadsTesting"]),
        // Search models: the interface with the catalog and the embedding backend, Pool's SigLIP 2 export through the engine, models converted to Core ML, and a fixed-vector embedder for tests.
        .library(name: "PoolModels", targets: ["PoolModels"]),
        .library(name: "PoolModelsSigLIP", targets: ["PoolModelsSigLIP"]),
        .library(name: "PoolModelsCoreML", targets: ["PoolModelsCoreML"]),
        .library(name: "PoolModelsTesting", targets: ["PoolModelsTesting"]),
        // Categories: the labels and the album gate, the linear head for photos with its pinned download, and a fixed labeler for tests.
        .library(name: "PoolCategories", targets: ["PoolCategories"]),
        .library(name: "PoolCategoriesHead", targets: ["PoolCategoriesHead"]),
        .library(name: "PoolCategoriesTesting", targets: ["PoolCategoriesTesting"]),
        // Profile: the catalog of traits, their answers, and the draft, review and shared profile an answer passes through.
        .library(name: "PoolProfile", targets: ["PoolProfile"]),
        .library(name: "PoolProfileHead", targets: ["PoolProfileHead"]),
        // Places: what a place is and how names compare, the offline GeoNames places and outlines, and a fixed lookup for tests.
        .library(name: "PoolPlaces", targets: ["PoolPlaces"]),
        .library(name: "PoolPlacesGeoNames", targets: ["PoolPlacesGeoNames"]),
        .library(name: "PoolPlacesTesting", targets: ["PoolPlacesTesting"]),
        // The index: what a pass asks of an index and is handed, the values and errors of indexing, and an in-memory index and a fixed text reader for tests.
        .library(name: "PoolIndex", targets: ["PoolIndex"]),
        .library(name: "PoolIndexSQLite", targets: ["PoolIndexSQLite"]),
        .library(name: "PoolIndexTesting", targets: ["PoolIndexTesting"]),
        // Indexing: the pass and its jobs on the index protocols, three encoders at once; text read by Vision.
        .library(name: "PoolIndexPipeline", targets: ["PoolIndexPipeline"]),
        .library(name: "PoolTextVision", targets: ["PoolTextVision"]),
        // The License Check: the publishable key, the status and the transport; the client with its state file on URLSession.
        .library(name: "PoolLicensing", targets: ["PoolLicensing"]),
        .library(name: "PoolLicensingURLSession", targets: ["PoolLicensingURLSession"]),
        // Background work: the scheduler and wake a pass is started by, the iOS and visionOS adapter on BackgroundTasks, and a manual scheduler for tests.
        .library(name: "PoolScheduling", targets: ["PoolScheduling"]),
        .library(name: "PoolSchedulingBackgroundTasks", targets: ["PoolSchedulingBackgroundTasks"]),
        .library(name: "PoolSchedulingTesting", targets: ["PoolSchedulingTesting"]),
        // The interfaces in one import, and the setup a host starts from: Photos, the people file, the open face model,
        // SigLIP 2, the SQLite index, downloads, places, text and the category labelers.
        .library(name: "PoolKit", targets: ["PoolKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.11.1"),
        .package(url: "https://github.com/pointfreeco/sqlite-data", from: "1.12.0"),
        .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.5"),
        // Same cap as the Pool app: Collections 1.7 does not build with the Swift 6.4 toolchain.
        .package(url: "https://github.com/apple/swift-collections", .upToNextMinor(from: "1.6.0")),
    ],
    targets: [
        .target(
            name: "IndexingPipelineKit",
            path: "Engine/IndexingPipelineKit/Sources",
            swiftSettings: engineSwiftSettings
        ),
        .target(
            name: "SearchEmbeddingKit",
            dependencies: [
                "IndexingPipelineKit",
                "Sentencepiece",
            ],
            path: "Engine/SearchEmbeddingKit",
            sources: ["Sources"],
            resources: [
                .copy("Resources/ModelAssets/siglip2_tokenizer.model"),
                .copy("PrivacyInfo.xcprivacy"),
            ],
            swiftSettings: engineSwiftSettings,
            linkerSettings: [.linkedLibrary("c++")]
        ),
        .target(
            name: "SearchEngineKit",
            dependencies: [
                "IndexingPipelineKit",
                "SearchEmbeddingKit",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SQLiteData", package: "sqlite-data"),
                .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            ],
            path: "Engine/SearchEngineKit",
            sources: ["Sources"],
            resources: [
                .copy("PrivacyInfo.xcprivacy"),
            ],
            swiftSettings: engineSwiftSettings
        ),
        // An interface holds protocols, values and errors on system frameworks only; an implementation
        // depends on interfaces only, never on another implementation.
        .target(name: "PoolSources", swiftSettings: strict),
        .target(name: "PoolFolderSource", dependencies: ["PoolSources"], resources: [.copy("PrivacyInfo.xcprivacy")], swiftSettings: strict),
        .target(name: "PoolSourcesTesting", dependencies: ["PoolSources"], swiftSettings: strict),
        .target(name: "PoolPhotoLibraryInternals", dependencies: ["PoolSources"], swiftSettings: strict),
        // The selected-photos picker is a PhotosUI category, which is not loaded unless PhotosUI is linked.
        .target(
            name: "PoolPhotoLibrary", dependencies: ["PoolSources", "PoolPhotoLibraryInternals"], swiftSettings: strict,
            linkerSettings: [.linkedFramework("PhotosUI", .when(platforms: [.iOS, .visionOS]))]),
        .target(name: "PoolFaces", swiftSettings: strict),
        .target(name: "PoolFacesVision", dependencies: ["PoolFaces"], swiftSettings: strict),
        .target(name: "PoolFacesCoreML", dependencies: ["PoolFaces", "IndexingPipelineKit"], swiftSettings: strict),
        .target(
            name: "PoolFaceGrouping",
            dependencies: ["PoolFaces", "PoolPeople", "PoolIndex", "PoolSearch", "PoolSources"],
            cSettings: [.define("ACCELERATE_NEW_LAPACK")],
            swiftSettings: strict),
        .target(name: "PoolFacesTesting", dependencies: ["PoolFaces"], swiftSettings: strict),
        .target(name: "PoolPeople", dependencies: ["PoolFaces"], swiftSettings: strict),
        .target(name: "PoolPeopleFile", dependencies: ["PoolPeople", "PoolSources"], swiftSettings: strict),
        .target(name: "PoolPeopleTesting", dependencies: ["PoolPeople"], swiftSettings: strict),
        .target(name: "PoolThumbnailsFile", dependencies: ["PoolSources"], resources: [.copy("PrivacyInfo.xcprivacy")], swiftSettings: strict),
        .target(name: "PoolSearch", dependencies: ["PoolSources"], swiftSettings: strict),
        .target(name: "PoolSearchScan", dependencies: ["PoolSearch", "PoolModels", "PoolSources"], swiftSettings: strict),
        .target(name: "PoolSearchGrammar", dependencies: ["PoolSearch", "PoolSources"], swiftSettings: strict),
        .target(name: "PoolSearchTesting", dependencies: ["PoolSearch", "PoolSources"], swiftSettings: strict),
        .target(name: "PoolDownloads", resources: [.copy("PrivacyInfo.xcprivacy")], swiftSettings: strict),
        .target(name: "PoolDownloadsURLSession", dependencies: ["PoolDownloads"], swiftSettings: strict),
        .target(name: "PoolDownloadsTesting", dependencies: ["PoolDownloads"], swiftSettings: strict),
        .target(name: "PoolModels", swiftSettings: strict),
        .target(name: "PoolModelsSigLIP", dependencies: ["PoolModels", "PoolDownloads", "PoolCategories", "SearchEmbeddingKit"], swiftSettings: strict),
        .target(name: "PoolModelsCoreML", dependencies: ["PoolModels", "PoolDownloads", "IndexingPipelineKit"], swiftSettings: strict),
        .target(name: "PoolModelsTesting", dependencies: ["PoolModels"], swiftSettings: strict),
        .target(name: "PoolCategories", swiftSettings: strict),
        .target(name: "PoolCategoriesHead", dependencies: ["PoolCategories", "PoolDownloads"], swiftSettings: strict),
        .target(name: "PoolCategoriesTesting", dependencies: ["PoolCategories"], swiftSettings: strict),
        .target(name: "PoolProfile", swiftSettings: strict),
        .target(name: "PoolProfileHead", dependencies: ["PoolProfile"], resources: [.copy("Resources/profile-head.json")], swiftSettings: strict),
        .target(name: "PoolPlaces", dependencies: ["PoolSources", "PoolSearch", "PoolDownloads"], swiftSettings: strict),
        .target(name: "PoolPlacesGeoNames", dependencies: ["PoolPlaces", "PoolSources", "PoolSearch", "PoolDownloads"], swiftSettings: strict),
        .target(name: "PoolPlacesTesting", dependencies: ["PoolPlaces", "PoolSources"], swiftSettings: strict),
        .target(name: "PoolIndex", dependencies: ["PoolSources", "PoolSearch", "PoolFaces", "PoolPlaces", "PoolCategories"], swiftSettings: strict),
        // GRDB stays an internal import: no GRDB type reaches a public signature.
        .target(
            name: "PoolIndexSQLite",
            dependencies: [
                "PoolIndex", "PoolSources", "PoolSearch", "PoolFaces", "PoolPeople", "PoolPlaces", "PoolCategories",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            resources: [.copy("PrivacyInfo.xcprivacy")],
            swiftSettings: strict),
        .target(
            name: "PoolIndexTesting", dependencies: ["PoolIndex", "PoolSources", "PoolSearch", "PoolFaces", "PoolPlaces", "PoolCategories"],
            swiftSettings: strict),
        .target(
            name: "PoolIndexPipeline",
            dependencies: [
                "PoolIndex", "PoolModels", "PoolPlaces", "PoolCategories", "PoolSearch", "PoolSources", "PoolFaces",
                .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
            ],
            swiftSettings: strict),
        .target(name: "PoolTextVision", dependencies: ["PoolIndex"], swiftSettings: strict),
        .target(name: "PoolLicensing", swiftSettings: strict),
        .target(name: "PoolLicensingURLSession", dependencies: ["PoolLicensing", "PoolSources"], resources: [.copy("PrivacyInfo.xcprivacy")], swiftSettings: strict),
        .target(name: "PoolScheduling", swiftSettings: strict),
        // iOS and visionOS only: its source is empty elsewhere, and PoolKit links it only there.
        .target(name: "PoolSchedulingBackgroundTasks", dependencies: ["PoolScheduling"], swiftSettings: strict),
        .target(name: "PoolSchedulingTesting", dependencies: ["PoolScheduling"], swiftSettings: strict),
        // The composition root: the one module that depends on implementations, to pick the defaults.
        .target(
            name: "PoolKit",
            dependencies: [
                "PoolSources", "PoolFaces", "PoolPeople", "PoolSearch", "PoolDownloads", "PoolModels", "PoolCategories", "PoolPlaces", "PoolIndex",
                "PoolPhotoLibrary", "PoolFolderSource", "PoolPeopleFile", "PoolThumbnailsFile", "PoolFacesCoreML", "PoolModelsSigLIP", "PoolIndexSQLite",
                "PoolDownloadsURLSession", "PoolPlacesGeoNames", "PoolTextVision", "PoolCategoriesHead", "PoolIndexPipeline", "PoolSearchScan",
                "PoolSearchGrammar", "PoolFacesVision", "PoolFaceGrouping", "PoolProfile", "PoolProfileHead",
                "PoolScheduling", .target(name: "PoolSchedulingBackgroundTasks", condition: .when(platforms: [.iOS, .visionOS])),
                "PoolLicensing", "PoolLicensingURLSession", "IndexingPipelineKit",
            ],
            swiftSettings: strict),
        // Each module's tests beside it; a test target names exactly the modules it imports.
        .testTarget(name: "PoolSourcesTests", dependencies: ["PoolSources", "PoolSourcesTesting"], swiftSettings: strict),
        .testTarget(name: "PoolThumbnailsFileTests", dependencies: ["PoolThumbnailsFile", "PoolSources"], swiftSettings: strict),
        .testTarget(name: "PoolFolderSourceTests", dependencies: ["PoolFolderSource", "PoolSources"], swiftSettings: strict),
        .testTarget(name: "PoolPhotoLibraryTests", dependencies: ["PoolPhotoLibrary", "PoolSources", "PoolSourcesTesting"], swiftSettings: strict),
        .testTarget(name: "PoolPhotoLibraryInternalsTests", dependencies: ["PoolPhotoLibraryInternals"], swiftSettings: strict),
        .testTarget(name: "PoolFaceGroupingTests", dependencies: ["PoolFaceGrouping", "PoolFaces", "PoolFacesTesting", "PoolIndex", "PoolIndexTesting", "PoolPeople"], swiftSettings: strict),
        .testTarget(name: "PoolFacesTests", dependencies: ["PoolFaces"], swiftSettings: strict),
        .testTarget(name: "PoolFacesCoreMLTests", dependencies: ["PoolFacesCoreML", "PoolFaces"], swiftSettings: strict),
        .testTarget(name: "PoolPeopleTests", dependencies: ["PoolPeople", "PoolFaces"], swiftSettings: strict),
        .testTarget(name: "PoolPeopleFileTests", dependencies: ["PoolPeopleFile", "PoolPeople", "PoolFaces"], swiftSettings: strict),
        .testTarget(name: "PoolSearchTests", dependencies: ["PoolSearch", "PoolSearchTesting", "PoolSources"], swiftSettings: strict),
        .testTarget(
            name: "PoolSearchScanTests",
            dependencies: ["PoolSearchScan", "PoolSearch", "PoolSearchTesting", "PoolModels", "PoolModelsTesting", "PoolSources"],
            swiftSettings: strict),
        // The sealed fixtures were labelled blind and run once on the frozen rules: never edit them.
        .testTarget(
            name: "PoolSearchGrammarTests", dependencies: ["PoolSearchGrammar", "PoolSearch", "PoolSearchTesting", "PoolSources"],
            resources: [.copy("Fixtures")],
            swiftSettings: strict),
        .testTarget(name: "PoolDownloadsTests", dependencies: ["PoolDownloads"], swiftSettings: strict),
        .testTarget(
            name: "PoolDownloadsURLSessionTests", dependencies: ["PoolDownloadsURLSession", "PoolDownloads", "PoolModelsSigLIP", "PoolModels"],
            swiftSettings: strict),
        .testTarget(name: "PoolModelsTests", dependencies: ["PoolModels", "PoolModelsTesting"], swiftSettings: strict),
        .testTarget(name: "PoolModelsSigLIPTests", dependencies: ["PoolModelsSigLIP", "PoolModels", "PoolDownloads", "PoolDownloadsTesting", "SearchEmbeddingKit"], swiftSettings: strict),
        .testTarget(name: "PoolModelsCoreMLTests", dependencies: ["PoolModelsCoreML", "PoolModels", "PoolDownloads"], swiftSettings: strict),
        .testTarget(name: "PoolCategoriesHeadTests", dependencies: ["PoolCategoriesHead", "PoolCategories", "PoolDownloads", "PoolDownloadsTesting"], swiftSettings: strict),
        .testTarget(name: "PoolProfileTests", dependencies: ["PoolProfile"], swiftSettings: strict),
        .testTarget(name: "PoolProfileHeadTests", dependencies: ["PoolProfileHead", "PoolProfile"], swiftSettings: strict),
        .testTarget(name: "PoolPlacesTests", dependencies: ["PoolPlaces", "PoolPlacesTesting", "PoolSources"], swiftSettings: strict),
        .testTarget(
            name: "PoolIndexPipelineTests",
            dependencies: [
                "PoolIndexPipeline", "PoolIndex", "PoolIndexTesting", "PoolModels", "PoolCategories", "PoolCategoriesTesting", "PoolFaces", "PoolFacesTesting",
                "PoolPlaces", "PoolPlacesTesting", "PoolSearch", "PoolSources", "PoolSourcesTesting",
            ],
            swiftSettings: strict),
        .testTarget(name: "PoolLicensingTests", dependencies: ["PoolLicensing"], swiftSettings: strict),
        .testTarget(name: "PoolLicensingURLSessionTests", dependencies: ["PoolLicensingURLSession", "PoolLicensing"], swiftSettings: strict),
        .testTarget(name: "PoolSchedulingTests", dependencies: ["PoolScheduling", "PoolSchedulingTesting"], swiftSettings: strict),
        .testTarget(name: "PoolIndexTests", dependencies: ["PoolIndex", "PoolIndexTesting", "PoolSources", "PoolSearch", "PoolCategories"], swiftSettings: strict),
        .testTarget(
            name: "PoolIndexSQLiteTests",
            dependencies: [
                "PoolIndexSQLite", "PoolIndex", "PoolSources", "PoolSearch", "PoolPlaces", "PoolCategories", "PoolFaces", "PoolPeopleTesting", "PoolPlacesTesting",
                "PoolSearchScan", "PoolSearchTesting", "PoolModels",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            // An index the store wrote before it moved into PoolKit.
            resources: [.copy("Resources/index-before-move.sqlite")],
            swiftSettings: strict),
        .testTarget(
            name: "PoolPlacesGeoNamesTests",
            dependencies: ["PoolPlacesGeoNames", "PoolPlaces", "PoolSearch", "PoolSources", "PoolDownloadsTesting"],
            swiftSettings: strict),
        .testTarget(
            name: "PoolKitTests",
            dependencies: [
                "PoolKit", "IndexingPipelineKit", "PoolPeopleFile", "PoolPeopleTesting", "PoolSourcesTesting", "PoolFolderSource", "PoolThumbnailsFile",
                "PoolIndexSQLite", "PoolIndexTesting", "PoolCategoriesTesting", "PoolDownloadsTesting", "PoolPlacesTesting", "PoolSearchGrammar",
                "PoolScheduling", "PoolSchedulingTesting", "PoolModelsSigLIP", "PoolCategoriesHead",
                "PoolLicensing", "PoolLicensingURLSession", "PoolFacesTesting", "PoolFaceGrouping", "PoolProfile", "PoolProfileHead",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: strict),
        .binaryTarget(
            name: "Sentencepiece",
            path: "Engine/Sentencepiece/Sentencepiece.xcframework"
        ),
    ]
)
