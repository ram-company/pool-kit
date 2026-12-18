# Models and downloads

What prepare() downloads, how the files are checked, which networks a download may use, and how to replace the downloader.

PoolKit's package carries no model weights. `prepare()` installs what is missing, once, into the config's `modelDirectory`: its `directory` unless you give another (see [Share the model between your apps](doc:Models#Share-the-model-between-your-apps)).

```swift
try await photos.prepare()
```

While it runs, `photos.modelDownload` says how far it has got. `fractionCompleted` is between 0 and 1 in every state, so a view binds it directly: `ProgressView(value: photos.modelDownload.fractionCompleted)`. Its states:

| State | Meaning |
|---|---|
| `.notStarted` | No `prepare()` has finished in this process, or the last one failed or was cancelled. The files may be there all the same. |
| `.checking` | `prepare()` runs and has not reported bytes yet. |
| `.downloading(completedBytes:totalBytes:)` | Files are arriving. |
| `.waitingForNetwork(completedBytes:totalBytes:)` | The download waits for a network it may use, and carries on by itself once one is back. |
| `.nothingToFetch` | `prepare()` finished without fetching: everything was there, or the config has no installer. |
| `.done(totalBytes:)` | `prepare()` finished after fetching. |

The value belongs to the config's model directory, so every `PhotoIndex` of that model directory in this process reads the same one. Calls to `prepare()` on one model directory run one at a time in a process. Across processes, such as an app and its extension, the standard install finishes one at a time: it downloads and checks the files without a lock, since a download can go on while the app is suspended and a suspended app must hold no lock file, then holds a lock file in the model directory only to mark the model complete and put the category head in place, waiting while another process finishes there. A file that is already in place and checked is not fetched again. A config with no installer takes no lock file and does not wait for another process; PoolKit takes none around your own `installMissing` either. After one ends, every `PhotoIndex` of the model directory in this process opens its index again, which is where the photo category files are read. A call cancelled while it waits throws `model.cancelled` and leaves the install incomplete. On iOS 27, macOS 27 and visionOS 27, `prepare(progress:)` takes a `Subprogress` and reports the same bytes into your `ProgressManager`.

## What it downloads

With the standard setup, `prepare()` fetches two things:

- **SigLIP 2**, the search model, in Pool's Core ML export, with the classifier that labels screenshots. Each file is pinned in PoolKit by address, size and SHA-256, so a file changed on the server is refused. A file that is already there and matches is not fetched again.
- **The photo categories file**, which labels photos that are not screenshots for auto albums. It comes from Hugging Face, pinned by revision, size and SHA-256.

The model files are 376 MB, and they live in the config's model directory. A second model directory downloads them again, so give all of one app's configs the same one. On iOS and visionOS PoolKit leaves them out of device backups; on a Mac they are backed up like any other file. [Privacy](doc:Privacy) says what else is left out.

`modelDownload` counts the bytes of what is missing: all of SigLIP 2's files while its install is not complete, with the files already there counting as done as they are checked, and the photo categories head when it is missing, once per model file, and a `prepare()` that fetched ends at `.done`. A file's bytes count as they arrive. Calling `prepare()` again fetches nothing that is there, so it is safe to call at every launch: once everything is installed, it ends at `.nothingToFetch`, or stays `.done` after a download in this process.

Until `prepare()` has run, a call that needs the model throws `model.not_installed`.

## Image model alone

An app that only compares pictures needs a quarter of the download. Pass `searchesText: false` to install SigLIP 2's image model alone (93 MB instead of 376 MB) and leave out the text model and the photo categories file:

```swift
let config = PoolConfig.standard(directory: directory, searchesText: false)
```

- **What works:** `index()`, `similarTo`, `similarGroups`, `embedding(of:)` for an image or a photo, `profile(_:)`, people, and every filter except categories.
- **What throws `not_supported`:** `search(text:)`, a query's `texts` and `excludedTexts`, `embedding(of:)` for a text, `similarities(of:to:)`, a text item in `fit(of:)`, and `watch`. No photo gets a category or an auto album.
- **Turning text on later:** the vectors are the same, so the index stays. Call `prepare()` with `searchesText: true` to fetch only the missing files; the next pass adds categories and runs any watches waiting in the index.
- **Shared model folders:** a whole install serves an app with `searchesText: false`, and an image-only install or repair never undoes another app's whole install.

## The first load

The first time the search model loads on the Neural Engine after your app is installed or updated, Core ML compiles it for the device; later loads are quick. On a Mac, and on iOS and visionOS when your app calls it in the background, `prepare()` does that load, so the person waits for it with the download rather than at the first pass or search. It does not wait for the whole download: the compile needs only the image model's files, so it starts as soon as those are placed and checked and runs beside the rest of the download. `modelLoad` can therefore read `.compiling` while `modelDownload` still reads `.downloading`, and `prepare()` returns when both have ended. If the download fails while the compile is under way, `prepare()` reports the download error without waiting for the compile to finish.

On iOS and visionOS with the standard setup, `prepare()` called in the foreground does not wait for the compile. It returns once the download ends, and the first pass embeds on a GPU copy of the model while the Neural Engine model compiles, then moves to the Neural Engine when the compile ends. `modelLoad` goes from `.loading` to `.loaded` without `.compiling`. The first photos are embedded within seconds of launch instead of after the compile, and the GPU copy takes more memory while it is loaded.

- The GPU copy embeds only while your app is in the foreground. A load made in the background loads the Neural Engine model directly. When the person leaves the app, the copy is kept but embeds nothing; when they come back, it embeds again until the Neural Engine model is there. A memory warning releases it.
- On a Mac, a pass that starts before the compile ends already embeds on a CPU and GPU copy until it does.

`photos.modelLoad` says where the load stands:

| State | Meaning |
|---|---|
| `.notLoaded` | No load has started in this process, or the first ones were cancelled. |
| `.compiling(expected:)` | The first load since an install. Core ML says nothing while it compiles, so `expected` is when it began and when it usually ends. It can run past the end. |
| `.loading` | A load of a model compiled before. |
| `.loaded` | The model has loaded in this process. |
| `.failed(error)` | The last load failed with `error`. A pass or an embeddings call that started it threw it too; `prepare()` does not. |

- A compile that fails does not fail `prepare()`: `modelLoad` reads `.failed`, and the first pass loads the model as before.
- Calls of `prepare()` that overlap on one model directory share one compile and all wait for it. A failed compile reads `.failed` in `modelLoad` for each of them, and a later call tries again.
- Cancel `prepare()` during the compile and the compile goes on while the app runs, so `modelLoad` reads `.compiling` until it ends. The next call waits for it, or finds it done.
- Model loads take turns in a process, but a search's text model never waits behind the image model's compile. A load that has not returned after 660 s of running time gives up its turn, so the loads behind it go on.
- `modelLoad` follows every load of the image model in the process: `prepare()`'s, a pass's and the [embeddings](doc:Search#Embeddings) calls'. When they overlap, it settles once the last one ends. A search loads only the text model, which it does not follow.
- `ProgressView(timerInterval: expected, countsDown: false)` shows a compile as a bar that fills over the time it usually takes.

## Share the model between your apps

To download the model once for two of your own apps, give both the same folder, one both apps can reach:

```swift
let config = PoolConfig.standard(directory: directory, modelDirectory: sharedFolder)
```

- Choosing and sharing that folder is your app's part. Each app keeps its own index in its `directory`.
- A model loads only when the folder holds a complete install of this build's files, each placed whole once its SHA-256 matches. Ship the same PoolKit version in both apps: a build with other model files fetches the files that differ.
- An install made by PoolKit 0.4 keeps working as it is: nothing is downloaded or checked again.
- Two apps that start the same first download at the same moment may each fetch a file. Each places it whole, and neither loads a half-written install. PoolKit holds a lock file in the model directory only while it marks the install complete and puts the category head in place.

The standard setup installs what is missing. A config with no installer, which puts its files in place itself, is built with `PoolConfig`'s initializer, which is `@_spi(PoolCLI)`.

## Which networks

Downloads go through the config's `downloader`. The standard one runs on `URLSession`. On iOS and visionOS it never uses cellular data, a personal hotspot or a network the person marked as expensive. Wi-Fi with cellular up behind it counts as Wi-Fi. With no network it may use, a download waits for one, whether it is about to start or already running, and `modelDownload` says `.waitingForNetwork` until it has one, so the app can tell the person why nothing moves. On a Mac it downloads on any network.

To allow expensive networks, or to use your own session, replace the downloader. `URLSessionDownloader` is in the `PoolDownloadsURLSession` product, which `import PoolKit` does not bring in: add it to your target.

```swift
import PoolKit
import PoolDownloadsURLSession

var config = PoolConfig.standard(directory: directory)
config.downloader = URLSessionDownloader.background(identifier: "com.example.gallery.models", policy: .standard)
```

`URLSessionDownloader.background(identifier:policy:)` downloads on a background session of that identifier, as the standard setup does on iOS and visionOS. `URLSessionDownloader(policy:)` downloads on the shared session, which stops when the system suspends the app.

## When the person leaves the app

On iOS and visionOS the standard setup downloads on a background `URLSession`. The system carries the download on while the app is suspended, and after it ends the app to free memory. `prepare()` asks for every missing file at once, so the system has them all in hand.

When the app runs again, call `prepare()` as at every launch. It joins the transfers that are still running and takes the files that finished meanwhile, then checks each file against its SHA-256 and installs it. `modelDownload` starts from the bytes that are already there.

A person who force-quits the app cancels the download: that is the system's rule for background sessions. The next `prepare()` carries on from where the download stopped when the system kept what had arrived, and fetches the file from its start when it did not.

When a download ends while the app is not running, the system starts the app in the background and hands it the session's identifier. Pass the identifier to PoolKit, and tell the system you are done when the call returns. In a SwiftUI app:

```swift
@main
struct GalleryApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
            .backgroundTask(.urlSession) { identifier in
                await photos.handleBackgroundDownloadEvents(for: identifier)
            }
    }
}
```

In an app delegate:

```swift
func application(
    _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
) {
    Task { @MainActor in
        await photos.handleBackgroundDownloadEvents(for: identifier)
        completionHandler()
    }
}
```

The call returns `false` at once for a session that is not PoolKit's, so an app with background sessions of its own handles those as before. An app that leaves the call out loses nothing: the next `prepare()` takes the finished files then.

On a Mac the download runs while the app does. A file that is in place stays, and the next `prepare()` fetches the rest.

In tests, `CannedDownloader` from the `PoolDownloadsTesting` product answers from set replies and keeps the test offline.

## When a download fails

| Code | Meaning | What to do |
|---|---|---|
| `model.download_failed` | The network failed, or the server answered with an error, such as "HTTP 404". | Check the network and call `prepare()` again. |
| `model.checksum_mismatch` | A file arrived damaged or changed. | Call `prepare()` again; the file is fetched anew. |
| `model.unwritable` | The directory cannot be written, or is full. | Give the config a directory the app can write to, with free space. |
| `model.cancelled` | The task was cancelled. | Call `prepare()` again to carry on. |

The photo categories file fails with its own codes: `category.download_failed`, `category.cancelled` and `category.unreadable`.

A cancelled or failed install never looks complete, and no file is installed before its SHA-256 matches: the next `prepare()` picks up the files that are missing.

## A compile that may be faster on the M6 and A20 Pro

The M6 and A20 Pro have two Neural Engines. There Core ML compiles each model twice the first time it loads, once for one engine and once split across both. PoolKit asks Core ML to compile only the split version, on one thread, which may make a model's first load faster. This is on unless your app turns it off, and it changes nothing on other chips or for models that run on the CPU or GPU alone.

It goes through a Core ML option Apple does not document, the one place PoolKit uses one, and an undocumented option can draw questions in App Store review. To turn it off:

```swift
var config = PoolConfig.standard(directory: directory)
config.fasterNeuralEngineCompile = false
```

Set it before you make the `PhotoIndex`. Once a `PhotoIndex` is made with it off, it stays off for every model the process loads after that, whatever later configs say. Whether the first load of PoolKit's models is faster has not been measured. A system that drops the option loads the models as before, and if a load with the option fails, PoolKit loads that model again without it and leaves the option off until the app quits.

## Another model

`PoolConfig.model` is the search model whose vectors the index holds. The standard setup runs SigLIP 2 only. Vectors are stored under their model's signature, so an index never mixes two models' vectors.

The `pool` command-line tool shows what other models look like in practice: its [models page](https://github.com/ram-company/pool-cli/blob/main/.docs/models.md) lists the optional ones and how they are converted.
