<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/header-dark.png">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/header-light.png">
  <img alt="PoolKit: on-device photo search, in your app" src=".github/assets/header-light.png" width="100%">
</picture>

<p align="center">On-device photo search for your iOS, macOS and visionOS app.</p>

<p align="center">
  <a href="#install">
    <img src=".github/assets/chips/swift-package.svg" alt="Swift package: pool-kit 0.7.1" />
  </a>
  <a href="https://docs.pool.day/quickstart">
    <img src=".github/assets/chips/platforms.svg" alt="iOS 18, macOS 15 and visionOS 2" />
  </a>
  <a href="LICENSE.md">
    <img src=".github/assets/chips/license.svg" alt="Pool Source-Available License 1.0" />
  </a>
</p>

PoolKit is the photo search engine behind [Pool](https://pool.day), as a Swift package. It searches a photo library by what the photos show, and it runs on the device: photos, vectors and search text never leave it.

```swift
let results = try await photos.search(text: "dog on a beach")
```

On an iPhone 17 Pro Max, a search over 50,000 photos takes 0.11 s.

## Install

```swift
.package(url: "https://github.com/ram-company/pool-kit", .upToNextMinor(from: "0.7.1"))
```

Add the `PoolKit` product to your target. You need iOS 18, visionOS 2, or macOS 15 on Apple silicon, and Swift 6.2. Releases are tagged 0.x versions. A patch release (0.7.x) never breaks the API, though it may add calls, and a breaking change always raises the minor version, so pin up to the next minor version, as above. The [changelog](https://docs.pool.day/versions) lists what each one changed.

On the M6 and A20 Pro, PoolKit sets a Core ML compile option Apple does not document, which may make a model's first load faster; nobody has measured it yet. App Store review may ask about an undocumented option. It is on by default, and `config.fasterNeuralEngineCompile = false` turns it off.

Building, testing and evaluating need no key. An app in production needs a free publishable key: [Keys](https://docs.pool.day/keys).

## Quick start

```swift
import PoolKit

let config = PoolConfig.standard(directory: .applicationSupportDirectory.appending(path: "PoolKit"))
let photos = PhotoIndex(config: config)
try await photos.prepare()  // the model files, once (about 376 MB)
try await photos.index()    // cancel the task to stop; the next call resumes from the last saved batch
let results = try await photos.search(text: "dog on a beach")
for match in results.matches { print(match.photo.id, match.score ?? 0) }
```

Your app asks for access to Photos first (`PHPhotoLibrary.requestAuthorization(for: .readWrite)`, with a usage description). `PhotoIndex` is `Observable`, so a SwiftUI view shows progress by reading `photos.status`. Everything throws `PhotoIndexError`, with a stable `code`, `isRetryable` and a `suggestion`.

To download the model once for two of your own apps, give both the same folder they can reach: `PoolConfig.standard(directory: …, modelDirectory: sharedFolder)`. Choosing and sharing that folder is your app's part; each app keeps its own index in its `directory`. Ship the same PoolKit version in both: a build with other model files fetches the files that differ.

An app that only compares pictures (similar photos, groups of lookalikes, embeddings of images) can leave the text model out: `PoolConfig.standard(directory: …, searchesText: false)` downloads 93 MB instead of 376 MB. Searching by text, watches and categories need the text model; turn it on later and the index stays, and `prepare()` fetches only the rest.

[Quickstart](https://docs.pool.day/quickstart) walks through each step, and [`Examples/PhotoSearch`](Examples/PhotoSearch) is a one-screen sample app with pictures, reasons and people.

| Guide | What it covers |
|---|---|
| [Search](https://docs.pool.day/search) | Filters by date, place, kind, album and person, similar photos, and the words in photos after `readText()` |
| [Indexing](https://docs.pool.day/indexing) | Progress, pauses for heat and power, and a first index that goes on after the person leaves the app |
| [Pictures](https://docs.pool.day/pictures) | Thumbnails for a grid, a tiny placeholder and an average colour |
| [Selected photos](https://docs.pool.day/limited-access) | When a person shares only some photos |
| [Watches](https://docs.pool.day/watches) | Hear about new photos that match a query |
| [People](https://docs.pool.day/people) and [Places](https://docs.pool.day/places) | Faces grouped and named, and place names offline |
| [Profile](https://docs.pool.day/profile) | What a person's photos say about them and how your app's items fit, on the device (experimental) |

## How it works

- **One vector per photo, made on the device.** A pass embeds photos with Google's SigLIP 2 through Core ML and keeps each photo's details and its vector in one SQLite file, never its pixels. On iOS and visionOS the standard setup uses the Neural Engine and the CPU. While the app is in the foreground and the Neural Engine model compiles for the first time, a copy on the GPU embeds in its place.
- **A search is a comparison.** Your text becomes a vector with the same model, and the photos that pass the filters are ranked by how close their vectors are to it.
- **Index once, then keep it current.** A pass resumes from the last saved batch after a stop or a relaunch, and later passes read what changed in the library instead of listing it whole.
- **Replace any piece.** Each capability is an interface module with its implementations beside it. `PoolConfig.standard(directory:)` puts the defaults together, and your app injects its own or a fake.
- **One engine.** The Pool app compiles these same files, so what you ship searches the way Pool does.

## Speed

On an iPhone 17 Pro Max with 50,409 photos, a first index embeds 77 photos a second. The whole first pass took 30 minutes, 18 of them waiting for the phone to cool. A search then takes 0.11 s, and the first after a launch 0.40 s. That is one phone and one library.

## Privacy

- Photos, vectors and search text stay on the device.
- PoolKit goes online for files, each once and checked by SHA-256: the model files and the photo category head when your app calls `prepare`, and the place data when your app installs it. Through Photos it also fetches copies of photos and videos that are only in iCloud, when indexing or your app asks for them.
- With a publishable key it sends the License Check: at most once a day, in the background, it tells platform.pool.day that your app runs on a device, with only the key, your bundle identifier and a random install ID. Never in Debug builds, the Simulator or unit tests.

[Privacy](https://docs.pool.day/privacy) has the details.

## Documentation

[Quickstart](https://docs.pool.day/quickstart) · [Search](https://docs.pool.day/search) · [Indexing](https://docs.pool.day/indexing) · [Pictures](https://docs.pool.day/pictures) · [Selected photos](https://docs.pool.day/limited-access) · [Watches](https://docs.pool.day/watches) · [People](https://docs.pool.day/people) · [Places](https://docs.pool.day/places) · [Profile](https://docs.pool.day/profile) · [Models](https://docs.pool.day/models) · [Keys](https://docs.pool.day/keys) · [Errors](https://docs.pool.day/errors) · [API reference](https://docs.pool.day/api/overview) · [Changelog](https://docs.pool.day/versions)

## What's inside

`import PoolKit` brings in everything an app calls. Each capability is also a library of its own, so an app can link only the interfaces it uses.

<details>
<summary>Every library</summary>

| Library | What it does |
|---|---|
| `PoolSources` | Where photos come from: the `AssetSource` protocol every photo source adopts, the photo record and its traits, a change to a library as a value (`LibraryChange`) with the inverse that takes it back, and the `ImageLoading` and `ThumbnailStore` protocols for loading pictures and keeping thumbnails. The image sizing rules the built-in sources share (`AssetSources`) and their video frame sampler are `@_spi(PoolCLI)`. |
| `PoolFolderSource` | A photo source over a folder of images and videos. |
| `PoolSourcesTesting` | An in-memory photo source for tests and previews, one that makes changes to the photos and albums it holds, and one whose person changes which photos they share. |
| `PoolPhotoLibrary` | A photo source over the Apple Photos library through PhotoKit: photos, albums, video frames and copies in iCloud, and changes to it: delete, favourite, hide, and albums. With access to selected photos it reads only those, and changes to the library need full access. Its fetch benchmarks, its initialiser for macOS internals and what it says it can read of them are `@_spi(PoolCLI)`. |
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
| `PoolModelsSigLIP` | Pool's SigLIP 2 model: installs its files through a downloader and embeds photos and text with them through `SearchEmbeddingKit`, with or without the GPU, and labels screenshots with the engine's screenshot head. Its compute-unit choices were measured on a Mac. The backend and the screenshot labeler are `@_spi(PoolCLI)`. |
| `PoolModelsCoreML` | Models converted to Core ML from their authors' weights, or brought as a folder in the same layout: checks an install against the original model, compiles and copies it, and embeds photos and text. It reads Unigram and CLIP tokenizers itself; your app hands in any other. Calibration times text in fresh processes, which only a Mac host can start, and until a model is calibrated its text runs on the GPU in the order measured on a Mac. `@_spi(PoolCLI)`. |
| `PoolModelsTesting` | A backend that gives fixed vectors to photos and texts, for tests and previews. `@_spi(PoolCLI)`. |
| `PoolCategories` | Auto albums: the errors of a labeler. A photo's category label, an album's summary, the gate a label passes to join its album, and the `CategoryLabeling` protocol that turns stored image vectors into labels are `@_spi(PoolCLI)`. |
| `PoolCategoriesHead` | Labels photos that are not screenshots (People, Food, Nature, Document…) with one linear layer over SigLIP 2 vectors, from Pool's weights file, which it downloads once from Hugging Face through a downloader, pinned by revision and checksum, into a folder your app picks. `@_spi(PoolCLI)`. |
| `PoolCategoriesTesting` | A labeler with set answers, for tests. `@_spi(PoolCLI)`. |
| `PoolProfile` | Experimental and not yet calibrated. What a person's photos say about them, read on the device at once with nobody asked anything: the fixed catalog of traits; a value as a probability, a choice, a selection, a level or an unknown with its reason, each with a short label and how much of its time window is indexed; facts from the photo files kept apart from what is inferred; and how well an app's own items fit the person, for ordering a catalog or filling in the app's own form in advance. Only for a profile that leaves the phone: the review the person sees and the shared profile they approve, the one value that can be encoded, which holds no photo. |
| `PoolProfileHead` | Experimental and not yet calibrated. Reads the catalog's traits from the vectors an index already holds, from however much is indexed so far: the small scorers the package ships for SigLIP 2, trained on public images, one per thing a photo may show, the days and weeks that show each, the rule that turns those into a value or an unknown, how much of a time window the index covers, and the tally that holds an app's items against a library's days. No pixels are read and nothing leaves the device. `@_spi(PoolCLI)`. |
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
| `PoolKit` | The interfaces in one import, and `PoolConfig`, what an app builds Pool from: the Photos library, the people record as a JSON file, a face model when you set one (none by default), SigLIP 2, the index as one SQLite file, a downloader on `URLSession`, the offline places, Vision's text reader and the category labelers. An app replaces the Photos library, the model, the downloader, the thumbnails and the face model; replacing the people record, the index, the places, the text reader or the labelers is `@_spi(PoolCLI)`. On iOS and visionOS the standard setup embeds photos on the Neural Engine and the CPU, with a GPU copy in the foreground while the Neural Engine model first compiles, and downloads only on networks that are not expensive. |
| `SearchEngineKit` | Embeds photos and text with SigLIP 2, keeps one vector per photo in SQLite, and searches by text, by a similar photo and by category. |
| `IndexingPipelineKit` | Indexes a stream of items at least once and resumes where it stopped, with the queue, workers and store you give it. |

</details>

## Used by

- [Pool](https://pool.day), for iPhone.
- [`pool`](https://github.com/ram-company/pool-cli), which searches a Mac's photos from the terminal.

## Credits

The search model is Google's SigLIP 2 (Apache 2.0). Its tokenizer runs on SentencePiece (Apache 2.0). [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists everything PoolKit includes.

## Licence

PoolKit is source-available under the [Pool Source-Available License 1.0](LICENSE.md), which brings in the [PoolKit Terms of Service](https://pool.day/sdk/terms). Build, test and evaluate free with no key; an app in production needs a free publishable key from [platform.pool.day](https://platform.pool.day), and is free up to 100,000 monthly active devices. [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists the licences of the software, models and data PoolKit uses.
