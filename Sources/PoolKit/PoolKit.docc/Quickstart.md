# Quickstart

Add PoolKit, fetch the models once, index the photo library and search it, all on the device.

PoolKit is the engine behind [Pool](https://pool.day): models, processing and search that understand photos and screenshots, as one Swift package for iOS, macOS and visionOS. It turns photos and text into vectors with Google's SigLIP 2 on the device, keeps them in SQLite, and searches them by what the photos show. Photos never leave the device.

## With a coding agent

Paste this into Claude Code, Codex, Cursor or another coding agent, in your app's project:

```text
Add on-device photo search to this app with PoolKit. First read https://docs.pool.day/llms-full.txt, which is PoolKit's whole documentation in one file. Follow its Quickstart step by step and use only the API it shows. Ask me before you add the package or change Info.plist.
```

## Requirements

- iOS 18, visionOS 2, or macOS 15 on Apple silicon, and Swift 6.2. Everything on this page works from those versions; [newer systems add a few things](doc:Quickstart#What-newer-systems-add).
- Access to the Photos library, full or to [selected photos](doc:LimitedAccess).
- No key while you build and test. An app in production needs a free [publishable key](doc:Keys).

## 1. Add the package

```swift
.package(url: "https://github.com/ram-company/pool-kit", .upToNextMinor(from: "0.5.0"))
```

In a Swift package of your own, the whole manifest reads:

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MyApp",
    platforms: [.iOS(.v18), .macOS(.v15), .visionOS(.v2)],
    dependencies: [
        .package(url: "https://github.com/ram-company/pool-kit", .upToNextMinor(from: "0.5.0")),
    ],
    targets: [
        .target(name: "MyApp", dependencies: [.product(name: "PoolKit", package: "pool-kit")]),
    ]
)
```

PoolKit's releases are tagged 0.x versions. A patch release (0.5.x) never changes the API, and a breaking change always raises the minor version, so pin with `.upToNextMinor(from:)`; the [changelog](https://docs.pool.day/versions) lists what each one changed. Add the `PoolKit` product to your app's target. A guide that imports another module, such as `PoolPhotoLibrary`, names the product to add with it.

The first build asks you to trust three Swift macros that arrive through a dependency, SQLiteData: `PerceptionMacros`, `StructuredQueriesMacros` and `StructuredQueriesSQLiteMacros`. Xcode shows a "Trust & Enable" prompt for each. On a build machine nobody can answer the prompts, so pass `-skipMacroValidation` to `xcodebuild` there.

> Note:
> This step is changing this week: PoolKit's source is being published at this address. Until it is, the repository is private, so write to licensing@pool.day for access.

## 2. Ask for photos

Your app asks for access first, with a usage description (`NSPhotoLibraryUsageDescription`):

```swift
await PHPhotoLibrary.requestAuthorization(for: .readWrite)
```

PoolKit never shows this prompt itself. On iOS and visionOS the person may share only some photos, and PoolKit then indexes exactly those: see [Selected photos](doc:LimitedAccess).

## 3. Index and search

```swift
import PoolKit

var config = PoolConfig.standard(directory: .applicationSupportDirectory.appending(path: "PoolKit"))
// Optional, for production only: not needed while you build and test.
config.publishableKey = Bundle.main.object(forInfoDictionaryKey: "PoolKitPublishableKey") as? String
let photos = PhotoIndex(config: config)
try await photos.prepare()  // the model files, once

// Index in a task of its own; search does not wait for it.
let indexing = Task { try await photos.index() }

// When the person searches, also while the index fills:
let results = try await photos.search(text: "dog on a beach")
for match in results.matches { print(match.photo.id, match.score ?? 0) }
if results.partial {
    print("\(results.coverage.embedded) of \(results.coverage.total) photos indexed so far")
}

_ = try await indexing.value  // the whole library; cancel the task to stop, and the next call goes on from there
```

Search does not wait for the pass. A first `index()` embeds the newest photos while it still lists the rest, so they are searchable within a second or two: after `prepare()`, on an iPhone 17 Pro Max with about 50,650 photos, after 0.8 to 1.6 seconds. The whole library takes longer. Until it is done, `search(text:)` answers from what is indexed so far: `results.partial` says the index is still filling and `coverage` how far it has got, so search again as it fills, or show its progress (below). A search in the first moments of a first index, before the pass has made the index, can throw `index.indexer_running` or come back empty with `partial` false: search again once `status` says `.embedding`. See [Search while it runs](doc:Indexing#Search-while-it-runs).

Each match says why it matched in `match.reasons`: the words it holds, its place, the dates or its category. See [Why a photo matched](doc:Search#Why-a-photo-matched).

Everything throws `PhotoIndexError`, with a stable `code`, `isRetryable` and a `suggestion`. [Errors](doc:Errors) lists every code.

To show a match, ask PoolKit for its picture: `try await photos.thumbnail(for: match.photo, fitting: size)`, with `size` in pixels. [Pictures](doc:Pictures) has the grid version, which shows something at once and then the sharp picture. `match.photo.id` stays the photo's PhotoKit local identifier, for anything else your app does with it. Every `async` call but `setKeepsCurrent(_:)` runs off the caller's actor. `setKeepsCurrent(_:)` and the calls that only record what the app asks for, such as `registerBackgroundTasks()`, run on it.

`PhotoIndex` is `Observable`, and `setup` reads every stage of getting search ready together: the model's `download`, its first load (`model`), the pass (`indexing`) and the `faces`. A SwiftUI view that reads it redraws as any of them changes:

```swift
struct SetupProgress: View {
    let photos: PhotoIndex

    var body: some View {
        let setup = photos.setup
        if case .downloading = setup.download {
            ProgressView(value: setup.download.fractionCompleted) { Text("Downloading the model") }
        } else if case .waitingForNetwork = setup.download {
            ProgressView(value: setup.download.fractionCompleted) { Text("Waiting for Wi-Fi") }
        } else if case .compiling(let expected) = setup.model {
            ProgressView(timerInterval: expected, countsDown: false) { Text("Preparing the model") }
        } else {
            switch setup.indexing {
            case .idle: EmptyView()
            case .embedding(let progress, _): ProgressView(value: Double(progress.total - progress.remaining), total: Double(max(progress.total, 1)))
            case .paused(.lowPower, _): Text("Paused for Low Power Mode")
            case .ready(let progress): Text("\(progress.embedded) photos indexed")
            default: ProgressView()
            }
        }
    }
}
```

Each stage keeps its own unit, and `setup.running` lists the ones working now. Without SwiftUI, follow `setup` with `Observations` or `withObservationTracking`: [Show progress](doc:Indexing#Show-progress) has both.

On iOS 27, macOS 27 and visionOS 27, hand `prepare(progress:)` and `index(progress:)` a `Subprogress` to report into your own `ProgressManager`. See [Indexing and progress](doc:Indexing).

Indexing pauses when the device is hot, and in Low Power Mode PoolKit holds back only the passes it starts itself, such as background wakes and resumed work: a pass your app starts runs. `config.power` changes that (see [Power](doc:Indexing#Power)). An index that stops before it is done starts again by itself: work that a kill, a crash or a dead battery cut short goes on the next time the app is active, and a pass stopped while the app is open, by your app or by the person from the system's progress, is tried again after a short wait. To keep a stopped pass stopped, set `config.resumesUnfinishedWork = false` (see [Stop and resume](doc:Indexing#Stop-and-resume)).

## 4. Let the download finish in the background

On iOS and visionOS the model files download on a background session, so the download goes on when the person leaves your app. When it ends while your app is not running, the system starts the app in the background; hand that event to PoolKit:

```swift
WindowGroup { ContentView() }
    .backgroundTask(.urlSession) { identifier in
        await photos.handleBackgroundDownloadEvents(for: identifier)
    }
```

An app that leaves this out loses nothing: the next `prepare()` takes the finished files. [Models and downloads](doc:Models#When-the-person-leaves-the-app) has the app delegate version.

On iOS and visionOS, PoolKit also keeps the index current [in the background](doc:Indexing#In-the-background) once your app opts in. To find people too, set a face model: `index()` then reads faces as well. See [People](doc:People).

## What newer systems add

The standard setup, the Photos source, indexing and search work from iOS 18, macOS 15 and visionOS 2. Newer systems add:

- From iOS 26: `indexContinuingInBackground(title:subtitle:)` keeps a first index the person starts running after they leave your app, with its progress shown by the system. See [Indexing and progress](doc:Indexing).
- From iOS 26, macOS 26 and visionOS 26: `Observations { photos.status }` is an async sequence of the status. A photo from the Photos library also carries its file type and the date it was added, `contentType` and `addedDate` on its record; below 26 both are `nil`.
- From iOS 27, macOS 27 and visionOS 27: the `Subprogress` calls above, and the captions, keywords and ratings set in Photos, which `PhotoQuery.caption` and `PhotoQuery.minimumRating` filter by.

## Next

- [The sample app](https://github.com/ram-company/pool-kit/tree/main/Examples/PhotoSearch): every step on this page in one screen on the person's own library, in the package's `Examples/PhotoSearch` folder, to build and run on an iPhone.
- [Indexing and progress](doc:Indexing): the statuses, cancelling, running again, and keeping the index current in the background.
- [Search and filters](doc:Search): dates, regions, kinds, albums, similar photos, paging, and reading a typed search.
- [Selected photos](doc:LimitedAccess): when the person shares only some photos.
- [Models and downloads](doc:Models): what `prepare` fetches and on which networks.
- [What's inside](doc:Libraries): replace the photo source, the downloader or any other piece.
