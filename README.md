<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/header-dark.png">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/header-light.png">
  <img alt="PoolKit: on-device photo search, in your app" src=".github/assets/header-light.png" width="100%">
</picture>

PoolKit is the photo search engine behind [Pool](https://pool.day), as a Swift package for iOS 18, macOS 15 and visionOS 2. It turns photos and text into vectors with Google's SigLIP 2 on the device, keeps them in SQLite, and searches them by what the photos show. It goes online for files: the model files and the photo category head when your app calls `prepare`, and the place data when it installs it, each once and checked by SHA-256; and, through Photos, copies of photos and videos that are only in iCloud when indexing or your app asks for them. With a publishable key it also sends the License Check below. Photos, vectors and search text stay on the device.

## Quickstart

```swift
import PoolKit

var config = PoolConfig.standard(directory: .applicationSupportDirectory.appending(path: "PoolKit"))
// Optional, for production only: not needed while you build and test.
config.publishableKey = Bundle.main.object(forInfoDictionaryKey: "PoolKitPublishableKey") as? String
let photos = PhotoIndex(config: config)
try await photos.prepare()  // the model files, once
try await photos.index()  // cancel the task to stop; the next call resumes from the last saved batch
let results = try await photos.search(text: "dog on a beach")
for match in results.matches { print(match.photo.id, match.score ?? 0) }
```

The key is optional while you build and test: PoolKit never checks it in Debug builds, the Simulator or unit tests, and a blank key is no key. To keep it out of source control, put `POOLKIT_PUBLISHABLE_KEY = pool_pk_…` in a git-ignored `Secrets.xcconfig`, include it from a committed xcconfig with `#include? "Secrets.xcconfig"`, and set `PoolKitPublishableKey` to `$(POOLKIT_PUBLISHABLE_KEY)` in Info.plist; PoolKit never reads the key from Info.plist or the environment itself. With a key, it tells platform.pool.day at most once a day, in the background, that your app runs on a device, sending only the key, your bundle identifier and a random install ID; search, indexing and models never wait on it. `await photos.licenseStatus` says what it found.

`PhotoIndex` is `Observable`, so a SwiftUI view shows progress by reading it:

```swift
struct IndexingProgress: View {
    let photos: PhotoIndex

    var body: some View {
        switch photos.status {
        case .idle:
            // No pass yet in this process: show progress only while prepare() runs.
            switch photos.modelDownload {
            case .checking: ProgressView()
            case .downloading: ProgressView(value: photos.modelDownload.fractionCompleted)
            default: EmptyView()
            }
        case .embedding(let progress, _): ProgressView(value: Double(progress.total - progress.remaining), total: Double(max(progress.total, 1)))
        case .ready(let progress): Text("\(progress.embedded) photos indexed")
        default: ProgressView()
        }
    }
}
```

On iOS 27, macOS 27 and visionOS 27, `prepare(progress:)`, `index(progress:)` and `readText(in:progress:)` also take a `Subprogress` from your own `ProgressManager`.

A pass does not read text. `try await photos.readText()` reads the text in the photos the index holds with Apple Vision, so `PhotoQuery.words` finds photos by the words in them, `hybrid` ranks by them too, and so does a plain `search(text: "…")` from then on (`text(of:)` reads one photo's text back); pass a `PhotoQuery` to read only some, such as screenshots. It reads each photo once, waits for its turn behind a running pass, and `SearchResults.filterCoverage` says how many photos it has read.

`PoolConfig.standard(directory:)` works from iOS 18, macOS 15 and visionOS 2 and needs access to the Photos library, full or to selected photos, which your app asks for first (`PHPhotoLibrary.requestAuthorization(for: .readWrite)`, with a usage description); replace any piece of the config with your own. A config you build with `PoolConfig`'s initializer has no installer unless you pass `installMissing`: `prepare()` then installs nothing, and a missing model throws `model.not_installed` saying so. Everything throws `PhotoIndexError`, with a stable `code`, `isRetryable` and a `suggestion`; its `localizedDescription` is the suggestion and the code, and never carries names, ids or paths. A cancelled pass is always `indexing.cancelled`, also when cancelled after `.ready` (auto albums run after it; nothing saved is lost). Search shows only the photos the person shares now: before it runs, photos they stopped sharing leave the index with everything read from them (removed as rows; their bytes may stay in the file's free pages until SQLite reuses them), and while the library cannot say what they share, `search` and `index()` throw `source.access_denied` or a sibling code instead. `photos.interpret("receipts from last spring in Tokyo")` reads the dates, places and kinds a search names as candidates your app offers as chips; `search(reading.query(accepting: chosen))` runs what the person chose, and search stays literal until they choose. On iOS and visionOS, `try photos.registerBackgroundTasks()` before launch ends and `try await photos.setKeepsCurrent(true)` keep the index current in the background, with `$(PRODUCT_BUNDLE_IDENTIFIER).pool.maintenance` under `BGTaskSchedulerPermittedIdentifiers` and `processing` under `UIBackgroundModes` in Info.plist. Searching by person needs a face model: set `config.faces` and call `readFaces()`. Not there yet: searching by the app that made a photo, and by descriptions.

## Selected photos

On iOS and visionOS a person can share only some photos (`PhotoLibrarySource.access == .limited`). PoolKit indexes exactly those: each pass lists the current selection, removes photos that left it before any model work, and embeds only what is new, so moving to full access later re-embeds nothing. Search never shows a photo that left the selection, even before the next pass. A host shows the state and offers more photos with what PoolKit already has:

```swift
import PoolPhotoLibrary

let shared = await PhotoLibrarySource.readableCount()     // "12 photos are available"
let changes = PhotoLibrarySource.changes()                // before the picker, so its closing is heard
Task {
    for await _ in changes {                              // selection edits and the picker closing
        try? await photos.index()
        // search again: results shown before the change may hold a photo no longer shared
    }
}
if PhotoLibrarySource.access == .limited {
    await PhotoLibrarySource.presentPicker(from: viewController)  // "Add more"
}
```

Without `PHPhotoLibraryPreventAutomaticLimitedAccessAlert` set to `YES` in your app's Info.plist, the system asks the person once per launch whether to select more photos, the first time the app reads the library. Set the key when your app offers its own "Add more" button; leave it out when it has none, so the person still has a way to share more. Only Settings can turn selected photos into full access, and the next pass keeps every photo already indexed. macOS has no selected-photos mode.

## Install

```swift
.package(url: "https://github.com/ram-company/pool-kit", exact: "0.4.0")
```

You need iOS 18, visionOS 2, or macOS 15 on Apple silicon, and Swift 6.2. The prebuilt tokenizer library has no Intel slice. Releases are tagged 0.x versions, and a 0.x release may change the API, so pin the exact version you build against. The [changelog](https://docs.pool.day/versions) lists what each one changed.

## What's inside

| Library | What it does |
|---|---|
| `PoolSources` | Where photos come from: the `AssetSource` protocol every photo source adopts, the photo record and its traits, a change to a library as a value (`LibraryChange`) with the inverse that takes it back, and the `ImageLoading` and `ThumbnailStore` protocols for loading pictures and keeping thumbnails. The image sizing rules the built-in sources share (`AssetSources`) and their video frame sampler are `@_spi(PoolCLI)`. |
| `PoolFolderSource` | A photo source over a folder of images and videos. |
| `PoolSourcesTesting` | An in-memory photo source for tests and previews, one that makes changes to the photos and albums it holds, and one whose person changes which photos they share. |
| `PoolPhotoLibrary` | A photo source over the Apple Photos library through PhotoKit: photos, albums, video frames and copies in iCloud, and changes to it: delete, favourite, hide, and albums. With access to selected photos it reads only those, and changes to the library need full access. |
| `PoolPhotoLibraryInternals` | What an Apple Photos source may ask of interfaces macOS does not document, as a protocol a Mac tool implements. |
| `PoolFaces` | Faces: the `FaceEmbedder` protocol every face model adopts, the `FaceReading` and `FaceGrouper` protocols, face vectors and records, and a face's box and measures. The gate that decides which faces shape groups, a face's anchor and its landmarks are `@_spi(PoolCLI)`. |
| `PoolFacesVision` | Finds the faces in a photo with Apple Vision: each face's box, pose, sharpness and capture quality. |
| `PoolFacesCoreML` | Turns a face into a vector with an open face model on Core ML, and knows which open models there are and where one is installed. |
| `PoolFaceGrouping` | Groups face vectors into people, exactly and whatever order the faces come in. |
| `PoolFacesTesting` | Seeded made-up face vectors and a fixed face embedder for tests. |
| `PoolPeople` | People: the errors a change to the people record throws. The `PeopleStore` protocol, the record of who the person named and what they decided, and the rules every change is checked against are `@_spi(PoolCLI)`. |
| `PoolPeopleFile` | Keeps the people record as one JSON file, safe against two writers at once. `@_spi(PoolCLI)`. |
| `PoolPeopleTesting` | In-memory people stores for tests and previews. `@_spi(PoolCLI)`. |
| `PoolThumbnailsFile` | Keeps thumbnails of any source: the most recently used in memory, bounded by their decoded size, and every small one in one compressed file that survives a relaunch, a cut-short write or two processes at once. |
| `PoolSearch` | What to search for and what comes back: the query with its filters, points, boxes and areas, why a query or a search is refused, a search's matches and an area search's picks, how far indexing has got, and what a typed search may mean: an interpretation's candidates, each tied to the words it was read from, and the query once some are accepted. The `SearchIndex` and `PeopleLookup` protocols a search reads through, the interpreter's protocol and vocabulary, and the area search's inputs are `@_spi(PoolCLI)`. |
| `PoolSearchScan` | Runs a query: the index's filters, exact region tests, then a scan of every vector that is left, ranked by the model's score, with words mixed in, excluded texts and near-duplicates folded; and the best few matches inside each area. `@_spi(PoolCLI)`. |
| `PoolSearchGrammar` | Reads dates, places, people, kinds and other filters out of a typed search by rules, without a model, and offers them as candidates; English first, German and Russian too. `@_spi(PoolCLI)`. |
| `PoolSearchTesting` | An in-memory index, a people lookup and an interpreter with set answers, for tests and previews. `@_spi(PoolCLI)`. |
| `PoolDownloads` | Downloads: the `Downloader` protocol, which networks a download may use, the SHA-256 check for downloaded files, and how a model folder is staged and put in place in one step. |
| `PoolDownloadsURLSession` | A downloader on `URLSession`: with the session or configuration you give it, or on a background session that goes on when the person leaves the app. |
| `PoolDownloadsTesting` | A downloader with canned replies for tests and previews, which records what it was asked for. |
| `PoolModels` | Search models: the catalog of models that run on the device and the signature each model's vectors are stored under. The `EmbeddingBackend`, `ImageEncoding` and tokenizer protocols a model adopts to embed photos and text are `@_spi(PoolCLI)`. |
| `PoolModelsSigLIP` | Pool's SigLIP 2 model: installs its files through a downloader and embeds photos and text with them through `SearchEngineKit`, with or without the GPU, and labels screenshots with the engine's screenshot head. Its compute-unit choices were measured on a Mac. The backend and the screenshot labeler are `@_spi(PoolCLI)`. |
| `PoolModelsCoreML` | Models converted to Core ML from their authors' weights, or brought as a folder in the same layout: checks an install against the original model, compiles and copies it, and embeds photos and text. It reads Unigram and CLIP tokenizers itself; your app hands in any other. Calibration times text in fresh processes, which only a Mac host can start, and until a model is calibrated its text runs on the GPU in the order measured on a Mac. `@_spi(PoolCLI)`. |
| `PoolModelsTesting` | A backend that gives fixed vectors to photos and texts, for tests and previews. `@_spi(PoolCLI)`. |
| `PoolCategories` | Auto albums: the errors of a labeler. A photo's category label, an album's summary, the gate a label passes to join its album, and the `CategoryLabeling` protocol that turns stored image vectors into labels are `@_spi(PoolCLI)`. |
| `PoolCategoriesHead` | Labels photos that are not screenshots (People, Food, Nature, Document…) with one linear layer over SigLIP 2 vectors, from Pool's weights file, which it downloads once from Hugging Face through a downloader, pinned by revision and checksum, into a folder your app picks. `@_spi(PoolCLI)`. |
| `PoolCategoriesTesting` | A labeler with set answers, for tests. `@_spi(PoolCLI)`. |
| `PoolPlaces` | Places: installing the place names and outlines, and their errors. What a place is, how place names compare in any case, accent or script, which names are a country's, a place's real outline, and the lookups that give a photo its place are `@_spi(PoolCLI)`. |
| `PoolPlacesGeoNames` | Place names and outlines offline, from one archive of GeoNames places and outlines that it downloads, checks and unpacks on the device. `@_spi(PoolCLI)`. |
| `PoolPlacesTesting` | A place lookup over a few fixed places, for tests and previews. `@_spi(PoolCLI)`. |
| `PoolIndex` | The index: what an indexing pass reports, how far it has got, the options and power policy it runs under, watches, and the errors of an index and of a pass. What a pass reads from and writes to an index, one protocol per job, the text reader and place names it is handed, and how photos group into events are `@_spi(PoolCLI)`. |
| `PoolIndexSQLite` | The index as one SQLite file: each photo's details, an R*Tree of locations, one half-float vector per photo and model, and what the opt-in jobs found, with one indexer per file at a time. An app that writes it in the background sets a file protection class that keeps it open while the device is locked. `@_spi(PoolCLI)`. |
| `PoolIndexPipeline` | The indexing pass on any index: reads a library's changes since the last pass, or lists it whole, then loads and embeds the photos that are new, and runs the opt-in jobs (the app that made a photo, text, places, faces, categories). The indexer is `@_spi(PoolCLI)`. |
| `PoolIndexTesting` | An index in memory and a text reader with set answers, for tests. `@_spi(PoolCLI)`. |
| `PoolTextVision` | Reads the text in photos with Apple Vision, as the text reader a pass is handed. `@_spi(PoolCLI)`. |
| `PoolLicensing` | The License Check's values: the plan and the status it reports. The publishable key's parsing and the transport the check sends through are `@_spi(PoolCLI)`. |
| `PoolLicensingURLSession` | The License Check: at most once a day, and once a month after a success, it tells the server that your app runs on a device, in the background, never in Debug builds, the Simulator or unit tests, and never without a key. `@_spi(PoolCLI)`. |
| `PoolScheduling` | What background work asks of the system: register a task id at launch, request a wake, hear the wake's end, and the Info.plist entries a task id needs. An app reaches it through `PhotoIndex` (`registerBackgroundTasks()`, `setKeepsCurrent(_:)`, `indexContinuingInBackground(title:subtitle:)`); only `SchedulingError` is in a plain `import PoolKit`. |
| `PoolSchedulingBackgroundTasks` | On iOS and visionOS, that scheduler on BackgroundTasks' processing tasks, which never ask for the network. `@_spi(PoolCLI)`. |
| `PoolSchedulingTesting` | A scheduler a test drives: wakes, expiries and app activations on demand. `@_spi(PoolCLI)`. |
| `PoolKit` | The interfaces in one import, and `PoolConfig`, what an app builds Pool from: the Photos library, the people record as a JSON file, a face model when you set one (none by default), SigLIP 2, the index as one SQLite file, a downloader on `URLSession`, the offline places, Vision's text reader and the category labelers. An app replaces the Photos library, the model, the downloader, the thumbnails and the face model; replacing the people record, the index, the places, the text reader or the labelers is `@_spi(PoolCLI)`. On iOS and visionOS the standard setup embeds photos on the Neural Engine and the CPU, never the GPU, and downloads only on networks that are not expensive. |
| `SearchEngineKit` | Embeds photos and text with SigLIP 2, keeps one vector per photo in SQLite, and searches by text, by a similar photo and by category. |
| `IndexingPipelineKit` | Indexes a stream of items at least once and resumes where it stopped, with the queue, workers and store you give it. |

Each capability gets an interface module of protocols and value types, and implementations in modules of their own, so your app links only the interfaces it uses and injects the implementations it wants, or fakes. The photo sources' interface, `PoolSources`, and its folder implementation are here, and so are faces: the `PoolFaces` interface, the open face model and grouping, and people: the `PoolPeople` interface and its JSON file, the values of a search, `PoolSearch`, and the search that runs a query, `PoolSearchScan`, and auto albums: the `PoolCategories` interface and the photo head. So is the Apple Photos source, `PoolPhotoLibrary`. `import PoolKit` brings in the interfaces, and `PoolConfig.standard(directory:)` puts the default implementations together. Plumbing that only `pool` replaces, such as the index and its jobs, the people record, the place lookups, the search model's backend, the category labelers, the license transport and background scheduling, is marked `@_spi(PoolCLI)`: it stays public, but a plain `import PoolKit` does not show it, and it carries no compatibility promise. The parts that use interfaces macOS does not document live in a separate package, `pool-kit-spi`, so an app that does not use them never downloads them.

- **Photos stay with your app.** The engine reads pixels only through the `AssetProvider` you pass in, and never imports Photos itself.
- **Models are files your app fetches.** `ModelAssetSearchPaths` points the engine at them. The package carries only the tokenizer and the model's export manifest, so it stays small.
- **One engine.** The Pool app compiles these same files, so what you ship searches the way Pool does.

## Used by

- [Pool](https://pool.day), for iPhone.
- [`pool`](https://github.com/ram-company/pool-cli), which searches a Mac's photos from the terminal.

## Credits

The search model is Google's SigLIP 2 (Apache 2.0). Its tokenizer runs on SentencePiece (Apache 2.0). [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists everything PoolKit includes.

## Licence

PoolKit is source-available under the [Pool Source-Available License 1.0](LICENSE.md), which brings in the [PoolKit Terms of Service](https://pool.day/sdk/terms). Build, test and evaluate free with no key; an app in production needs a free publishable key from [platform.pool.day](https://platform.pool.day), and is free up to 100,000 monthly active devices. [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists the licences of the software, models and data PoolKit uses.
