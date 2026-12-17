# Indexing and progress

How PhotoIndex indexes the Photos library and reads the text in photos, what each status means, how to cancel and resume, and what a pass returns.

`index()` runs one pass over the config's photo library: it reads the library, embeds every photo that has no vector yet, then puts photos into their auto albums.

```swift
let summary = try await photos.index()
```

The first time, the pass does not wait for the whole library. It lists the newest photos first and embeds them while it lists the rest, so the first photos are searchable within a second or two. On an iPhone 17 Pro Max with about 50,650 photos and the model already compiled, the first photos were searchable after 0.8 to 1.6 seconds and the newest 1,000 after 8.4 to 9.1 seconds, where PoolKit 0.5.6, which listed the whole library first, took 15.3 to 17.7 and 21.9 to 24.2. The whole library takes as long as before. `status` goes from `.readingLibrary` to `.embedding` and stays there until `.ready`.

## List the library while the model downloads

On a first launch the model is still downloading, and `index()` cannot embed without it. `listLibrary()` lists the photo library into the index by itself: no photo is loaded, and the model is not made, loaded or asked for. Call it beside `prepare()`:

```swift
async let listed = photos.listLibrary()
try await photos.prepare()
_ = try await listed
try await photos.index()
```

- What it lists is what a search by filters alone and `locations(in:)` answer from: each photo's date, location, kind, whether it is a favourite or a screenshot, its albums and its events, and its place once the place files are installed. A search with a text still needs the model.
- A library never listed before is saved run by run as it is read, newest first: the first photos are in the index within the first second, and a search meanwhile answers from those listed so far.
- Once a listing has ended, a library that keeps a history of its changes, as Photos does under full access, is asked only what changed since: the `index()` after it does not list the library again.
- `status` follows the listing and ends at `.idle`, or at `.ready` when every photo listed already has its vector. It returns an `IndexSummary`, with nothing embedded.
- It takes its turn with passes: asked while a pass runs it waits for it, and an `index()` asked while it runs waits for it, so call `index()` once it has returned, as above. While another process indexes the directory it throws `index.indexer_running`.
- Cancel the task to leave: it throws `indexing.cancelled`, and what was saved stays. A listing cut short is not tried again by itself and leaves nothing in `unfinished`: the next call or pass lists the library again from its newest photo.
- The power setting does not hold it back. As before a pass, photos the person no longer shares leave the index first.

## Show progress

`PhotoIndex` is `Observable`, and `photos.status` is the pass's latest `IndexStatus`. A SwiftUI view that reads it redraws when it changes:

```swift
struct IndexingStatus: View {
    let photos: PhotoIndex

    var body: some View {
        switch photos.status {
        case .readingLibrary(let listing?):
            ProgressView(value: Double(listing.total - listing.remaining), total: Double(max(listing.total, 1))) {
                Text("Reading the library")
            }
        case .readingLibrary, .listingLibrary: Text("Reading the library")
        case .savingLibrary(_, let done, let total):
            ProgressView(value: Double(done), total: Double(max(total, 1))) { Text("Saving the library") }
        case .loadingModel: Text("Loading the model")
        case .embedding(let progress, _):
            ProgressView(value: Double(progress.total - progress.remaining), total: Double(max(progress.total, 1)))
        case .ready(let progress): Text("\(progress.embedded) photos indexed")
        default: EmptyView()
        }
    }
}
```

- Read `status` from any actor. Observers are told on the main thread: a SwiftUI view, `Observations` created on the main actor, or `withObservationTracking` called on the main thread hears every change after its read, so it always ends at the last value. It may see only the latest of several. An observer that starts on another thread can miss a change that lands while it starts.
- `status` is the index's, not one call's. Every `PhotoIndex` of the directory in this process reads the same value, and background passes show in it.
- It is `.idle` until a pass reports in this process. That says nothing about what the index on disk holds: `try await photos.progress()` reads that, so at launch an app can tell a library indexed before from a first run.
- After a pass that ends well, it stays at that pass's last status: `.ready`, or `.paused` when the power setting paused it. After a pass that fails or is cancelled, it goes back to what it was before that pass.
- A call waiting behind another pass reads that other pass.
- On iOS 26, macOS 26 and visionOS 26, `Observations { photos.status }` is an async sequence of it. The sequence does not end when a pass ends: break out of the loop when you have what you need, or cancel the task that reads it.
- On iOS 18, macOS 15 and visionOS 2, read it in `withObservationTracking` on the main actor and register again from `onChange`. That reads the latest value, not every value. A weak reference ends the chain once your app lets the `PhotoIndex` go:

```swift
@MainActor func follow(_ photos: PhotoIndex) {
    withObservationTracking { print(photos.status) } onChange: { [weak photos] in
        Task { @MainActor in if let photos { follow(photos) } }
    }
}
```

### Every stage at once

`photos.setup` reads `status` together with the model's download (`modelDownload`), the model's first load (`modelLoad`, see [The first load](doc:Models#The-first-load)) and the faces (`faces`, see [Read faces](doc:People#Read-faces)). Nothing stores it: each read takes the four values as they are, so a view that reads it redraws when any of them changes, and on iOS 26, macOS 26 and visionOS 26 `Observations { photos.setup }` is one stream of all four.

- `setup.running` lists the stages working now: `.download`, `.model`, `.indexing` and `.faces`, in that order. Two at once is normal, since a pass loads the model while it lists the library.
- Each stage keeps its own unit: bytes, a time range, photos, faces. PoolKit weighs none against another, so an app that shows one bar gives each stage a share of its own.
- `findsFaces` says whether the config reads faces. Without it, `faces` stays `.notStarted`: don't wait for it.

### With your own progress tree

On iOS 27, macOS 27 and visionOS 27, `index(progress:)` takes a `Subprogress` from your `ProgressManager`:

```swift
let overall = ProgressManager(totalCount: 2)
try await photos.prepare(progress: overall.subprogress(assigningCount: 1))
try await photos.index(progress: overall.subprogress(assigningCount: 1))
```

On a first index the embedding starts while the library is still listed; from then on only the embedding counts.

- Each photo counts three times, as the library lists it, as the listing is saved and as it is embedded, so it moves while the library is listed and saved. The total holds 30 steps for loading the model from the first count: each second of the wait moves one, and the rest complete when embedding starts. With a source that cannot count its photos ahead it counts only the embedding. A pass that looks at a changed library again may raise the total.
- It finishes when the call returns, not at `.ready`, because auto albums run after `.ready`.
- Auto albums run after the last photo, so it stays short of full until the call returns.
- If the call throws, Foundation counts the subprogress as done once the call returns, as it does for any subprogress let go early. Check the error.

## Statuses

`IndexStatus` is an enum. `PhotoIndex` reports these:

| Status | Meaning |
|---|---|
| `.readingLibrary(IndexProgress?)` | Listing the photo library. `total` is the photos in the library and `remaining` those not listed yet. Nil at the start of every pass, and throughout for a source that cannot count its photos ahead; the Photos library can. On a first index it ends when the first photos are listed: the pass embeds them while it lists the rest. |
| `.listingLibrary(LibraryStep)` | Listing the rest of the library once its photos are listed: its people, its albums, then the faces it names. Not reported on a first index once the embedding has started. |
| `.savingLibrary(LibraryStep, done:, total:)` | Saving what the listing found, one step after another: the photos and the rows of photos gone, their albums, every dated photo grouped into events, then the located photos given their places. `done` of `total` counts that step's rows and moves every 1,000 of them. Not reported on a first index once the embedding has started. |
| `.loadingModel` | Loading SigLIP 2. Told again every second while the pass waits for it. |
| `.embedding(IndexProgress, photosPerSecond:)` | Embedding photos. `IndexProgress` has `total`, `embedded`, `failed`, `located`, `remaining` and `isComplete`. On a first index `total` is the library's count from the first photos listed, the count Photos gives ahead, so the bar does not start full, and `isComplete` stays false until the whole library is listed and embedded. |
| `.ready(IndexProgress)` | The embedding is done. It is not the end of the pass: photos go into their auto albums after it, then, with `config.faces`, the pass reads faces (`.readingFaces`) and reports `.ready` again, or `.paused` when the power setting holds it. `index()` returns after that. `readText` ends with it too. |
| `.readingText(read:withText:)` | `readText` is reading: the photos read so far in this call, and how many of them have text. |
| `.readingFaces(read:faces:)` | Reading faces, in `readFaces()` or in a pass with `config.faces` once it has embedded: the photos read so far in this run, and the faces found in them. See [People](doc:People#Read-faces). |
| `.paused(IndexPause, IndexProgress)` | The power setting holds indexing back: `.lowPower` (only a pass PoolKit started itself), `.heat`, `.notCharging` or `.byApp`. See [Power](doc:Indexing#Power). |
| `.idle` | Nothing is running. Also where `listLibrary()` ends while photos still wait for their vectors. |

The other cases (`readingCreators`, `describing`) belong to opt-in jobs that `PhotoIndex` does not run. A later PoolKit can add a status, so a `switch` over `status` ends in `default`, as the views on this page do, or `@unknown default`.

## Search while it runs

A search does not wait for the pass to finish. `search(text:limit:)` returns what is indexed so far, and a `PhotoQuery` does the same with `allowPartial = true`. `SearchResults.partial` says whether the answer is partial and `coverage` how far the index has got.

## Start where the person is looking

`index(startingWith:)` takes a `PhotoQuery` and embeds the photos its filters leave in first, newest first, then every other photo, newest first. It says where a pass starts, never what it covers: the whole library is indexed either way.

```swift
// The trip the person just opened.
var trip = PhotoQuery()
trip.from = tripStart
trip.to = tripEnd
try await photos.index(startingWith: trip)

// The part of the map on screen.
var onScreen = PhotoQuery()
onScreen.areas = [Area(shape: .circle(center: Coordinate(latitude: 41.69, longitude: 44.80), radius: 5_000))]
try await photos.index(startingWith: onScreen)

// Favourites first.
var favourites = PhotoQuery()
favourites.favoritesOnly = true
try await photos.index(startingWith: favourites)
```

- Call it while a pass is running and that pass turns to these photos within 256 photos; the call then returns with the pass after it, as `index()` does. The order lasts until a pass with it ends well, or a later call names another. It is kept with the unfinished pass (`UnfinishedWork.startingWith`), so a pass that goes on after a kill, a stop, a pause or a cancelled call, a plain `index()` and PoolKit's own included, starts with the same photos. To go back to the newest first before then, name every photo: `index(startingWith: PhotoQuery())`.
- On a first index, Photos reads the photos a query's dates, kinds and favourites name ahead of the listing, up to 4,096 of them, so they are the first to be searchable. A region counts from the moment the listing, which reads newest first, reaches its photos. An album, event or place counts once the pass has saved them, which on a first index is when the listing ends: an album's photos are not read ahead.
- `IndexOptions.limit` counts in this order: with a limit of 500, the first 500 photos in it.
- The query's texts, order and paging are not used. A filter by person throws `not_supported`; filters that cancel each other out throw `search.invalid_query`.
- `indexContinuingInBackground(title:subtitle:startingWith:)` does the same for a first index the person starts (iOS 26).

## Index only a subset

`index(in:)` lists the library and embeds only the photos `query`'s filters leave in, newest first, then stops instead of continuing through the rest of the library.

```swift
// Embed only this year's photos.
var thisYear = PhotoQuery()
thisYear.from = startOfYear
try await photos.index(in: thisYear)

// Embed only one album.
var trip = PhotoQuery()
trip.albums = ["Summer 2026"]
try await photos.index(in: trip)
```

- When `config.faces` is set and `indexOptions.readsFaces` is true, faces are read for the same matching photos only.
- `IndexProgress.isComplete` stays false while photos outside the query remain unembedded.
- Until the pass finishes, `unfinished` records the query in `UnfinishedWork.scope`, so automatic resumption continues only over those photos.
- The query's texts, order and paging are not used. A filter by person throws `not_supported`; filters that cancel each other out or name an unknown album, place or event throw `search.invalid_query` or the matching index error.
- `indexContinuingInBackground(title:subtitle:in:)` does the same for a continued background pass (iOS 26).

## Stop and resume

Cancel the task that called `index()`. The call throws `indexing.cancelled` (the case `.indexing(.cancelled)`, whatever was under way), also when you cancel after `.ready` while auto albums still run. A cancel that comes after the pass has finished its work can still return its summary. The pass writes nothing more and rolls back what it was writing, so nothing saved is lost. A listing of the Photos library that was under way stops too, and is never saved as if it were the whole library. The next `index()` resumes from the last saved batch: it embeds only the photos that have no vector for their current pixels, the ones the stopped pass never reached and the batches it was still encoding (one with the standard setup on iOS and visionOS, one per encoder in `IndexOptions.encoders` otherwise). While the app is open, PoolKit tries a stopped pass again by itself after a short wait, unless `config.resumesUnfinishedWork` is off (see below).

```swift
let pass = Task { try await photos.index() }
pass.cancel()
```

### After a kill, a crash or a dead battery

`photos.unfinished` lists the work a call started and did not finish: a pass (`.index`), reading text (`.text`) or reading faces (`.faces`), each with the photos it was asked for and, for a text or face job given one, its `newest` count, so a job that goes on later reads the newest that many again, counted when it starts: photos added since can move the window. It is kept on disk, so it holds across launches. `keepsCurrent`'s own passes, which never fetch from iCloud, add no entry: the next wake or time the app is active goes on with them.

```swift
if photos.unfinished.contains(where: { $0.kind == .index }) {
    try await photos.index()   // goes on from the last saved batch
}
```

- Nothing needs asking. The first time the app is active after a launch (on a Mac, where there is no scheduler, as soon as the `PhotoIndex` is made), PoolKit goes on with the index, then reads the text and the faces that were left, as a pass while the app is open. With `keepsCurrent` on, the text and the faces wait for the pass that runs each time the app becomes active, so they are read after that pass brings in photos edited meanwhile.
- A call that ends with work left while the app is open, stopped, cut short or failed, is tried again after a wait: about a second first, then about 2.7, 7.4, 20 and 55 seconds, then once a minute, each moved up or down by at most 11 percent. A try that saves photos or finishes a job starts the waits over. This includes a pass the person stopped from the system's progress indicator and one your app cancelled: to keep a stopped call stopped, set `config.resumesUnfinishedWork = false`.
- While the app is away nothing is tried on the clock: the next time the app becomes active, PoolKit tries at once.
- A pass the power setting paused waits for the device, not for the clock. While the app stays active, PoolKit goes on as soon as the device has cooled, Low Power Mode is off (it holds back only PoolKit's own passes) or, on iOS and visionOS, the charger is plugged in; while the app is away, at its next activation.
- With `keepsCurrent` on, a background wake goes on too. It indexes and reads text only from photos on the device, and never reads faces: a wake never fetches from iCloud, so the photos only there wait for the next time the app is active.
- To decide yourself, set `config.resumesUnfinishedWork = false`: then PoolKit goes on with nothing by itself (with `keepsCurrent` on, its wakes and the pass on each activation still run), and the next call of that kind goes on from where it stopped.
- A pass that ends well takes its entry off the list; one the power setting paused keeps it.

What survives:

- After a kill or a crash, every batch the pass saved is there, and at most the batches in flight are embedded again: one per encoder.
- After a dead battery, the index may also miss the last few batches it reported saved, because it trades that for speed. They are embedded again by the next pass; the index always opens.
- PoolKit's own small files (one `unfinished-…json` per unfinished job, `background.json`) are written whole and flushed to the storage, so a power cut leaves either the old version or the new one.

## Run it again

Call `index()` again to pick up photos that are new or were edited: a pass embeds only what has no vector for its current pixels. Before anything else, it removes photos the person no longer shares with the app.

With full access, a pass after the first asks Photos what changed since the last one instead of listing the whole library, so its cost follows what changed, not the library's size. It lists everything instead:

- on the first pass, and under selected photos, where Photos' history cannot say which photos are shared;
- when Photos' history no longer reaches back to the last pass, or cannot say what a change was;
- when what the history says does not add up to the number of photos the library holds;
- once after a system update that gives more of each photo (the file type and date added from iOS 26, macOS 26 and visionOS 26; captions, keywords and ratings from 27), so every photo gets them.

Where a pass got to in that history is saved in the same write as the changes it covers, and taken before a full listing starts, so a stop, a kill or a change made during the pass never makes the next one skip a change or a deletion.

One pass runs on an index at a time:

- **In your app.** An `index()` called on a `PhotoIndex` while its pass runs joins the pass that starts after it. Every call on that `PhotoIndex` meanwhile shares that pass and its result, so a change your app saw is never missed. A caller that cancels leaves the pass, and the last caller to leave stops it. Another `PhotoIndex` of the same directory queues its own pass.
- **Across processes.** While another process indexes the directory, such as an extension, `index()` throws `index.indexer_running`, which is retryable.

## Read the text in photos

A pass does not read text. `readText(in:)` does: it reads the text in the photos the index holds with Apple Vision, on the device, so a query's `words` and `hybrid` can find photos by it, and `search(text:limit:)` ranks by it from then on. See [Search](doc:Search#Text-in-photos).

```swift
try await photos.index()

var screenshots = PhotoQuery()
screenshots.kinds = [.screenshot]
let summary = try await photos.readText(in: screenshots)   // readText() reads every photo
```

- The query's filters say which photos to read. Its texts, order and paging are not used, `limit` included. Videos are not read.
- `readText(in:newest:)` reads only the newest `newest` photos the query leaves in, by date, read or not. A later call with a larger number reads only what is new among them, and a smaller one reads nothing. Inside them the order is the same as without it. A number below 1 throws `search.invalid_query`.
- It reads the config's photo library. A query whose `sources` leave that library out throws `not_supported`.
- It reads only photos whose text is unread, so call it after each `index()`: it reads what is new. An edit clears a photo's text, and the next call reads the photo again.
- It reads each photo at 1,024 pixels on its short side, or at its own size when it is smaller. It reads its unread photos a run of the newest 1,000 at a time, newest run first. Inside a run it reads the photos on the device first, newest first, then the photos only in iCloud, those most likely to hold text first: PoolKit scores them once from the search vectors the index holds, an index without them keeps the newest-first order, and photos not embedded yet come last. So last month's photos in iCloud are read before a photo from years ago that happens to be on the device. The order changes, not what is read: with `newest:` the same photos are read, the runs only split them. A call that may not download, as in a background wake, reads in one run, newest first. For a photo only in iCloud it asks Photos for a copy at that size, and downloads the photo's own file only when that copy comes back too small or Photos cannot draw one. A copy that fails on the network or runs out of time leaves the photo for the next call. A photo that cannot be loaded now counts in `unreadable` and waits for the next call.
- The power setting holds it as it holds a pass your app starts: by default only when the device is seriously hot, since Low Power Mode leaves your app's own calls running (see [Power](doc:Indexing#Power)). A held call returns with the text read so far and `TextSummary.paused` set to the reason, `status` reads `.paused(reason, progress)`, and the rest stays in `unfinished`, which PoolKit goes on with while the app is active once the power setting lets its own work run: by default, once the device has cooled and Low Power Mode is off.
- `status` reports `.readingText(read:withText:)`, then `.ready`. On iOS 27, macOS 27 and visionOS 27, `readText(in:progress:)` takes a `Subprogress`: its counts are the photos read of those that were unread when the call began.
- It writes through the same writer as `index()`. Called while a pass or another `readText` runs in your app, it waits for its turn. While another process indexes the directory, it throws `index.indexer_running`.
- Cancel the task to stop. The call throws `indexing.cancelled`, the text saved so far stays, and the next call reads the rest.
- It returns a `TextSummary`: `read`, `withText`, `unreadable`, `duration` and `paused`.
- The background passes of `setKeepsCurrent(_:)` never start reading text. A wake only goes on with a `readText` call that was cut short, and reads only photos on the device. Call `readText` while your app runs.

Once you set `config.faces`, a pass reads faces after it embeds, and `readFaces()` reads them without a pass, listing the library itself (see [Read faces](doc:People#Read-faces)). `PhotoIndex` does not run the other opt-in jobs: the app that made a photo, and descriptions.

## What a pass returns

`IndexSummary` holds what the pass did: `embedded`, `failed`, `unavailable` (photos whose image could not be loaded this pass: a load that ran out of time, and any photo the device could not load from a source that also keeps photos in iCloud, in a pass that does not fetch from iCloud, stay pending for the next pass; a photo no lane could load, iCloud included, is stored as a failure, which `retryFailures` tries again), `timedOut` (of those, the loads that ran out of time), `fromLocal` and `fromRemote` (images that came from the device and from iCloud), `duration` and `embeddingDuration` (the part spent embedding), and the final `progress`.

## Your own image manager

Indexing, reading text and viewing all load pictures through the Photos source's loader, an `ImageLoading`. By default it is PhotoKit's default image manager. Hand it the caching manager your grid already uses, and the pictures it prepares serve PoolKit too:

```swift
let manager = PHCachingImageManager()
config.photoLibrary = PhotoLibrarySource(images: .photoKit(manager))
```

An app with its own picture pipeline gives any `ImageLoading` instead. The source keeps its own time limits around every load, and a loader's failure is what the caller hears.

## Options

`PoolConfig.indexOptions` says how a pass schedules its work: how many photos load at once (`localWorkers`, `remoteWorkers`), how many encoders run (`encoders`), whether photos that failed before are tried again (`retryFailures`), how many photos one pass embeds at most (`limit`), and whether a pass reads faces after embedding when `config.faces` is set (`readsFaces`, true by default). The standard setup picks them by platform: on iOS and visionOS a pass runs one encoder on the Neural Engine, and on a Mac it keeps the defaults of `IndexOptions`. On iOS and visionOS the GPU is used only in the foreground, and only until the Neural Engine model's first compile after an install or update ends: see [The first load](doc:Models#The-first-load). A count set below the least a pass can run with is kept as that least: one local read, one encoder and no iCloud fetch. With `remoteWorkers` at 0 nothing is fetched from iCloud, by a pass or by `readText` and `readFaces`: photos only there stay pending, and their text and faces unread.

```swift
var config = PoolConfig.standard(directory: directory)
config.indexOptions.limit = 500   // embed at most 500 photos in this pass
```

## Power

`config.power` decides when indexing may use the device. Every pass, `readText(in:)` and `readFaces()` ask it before they start, once the library is listed and before each photo they load, background wakes included:

```swift
config.power = .pauseOnLowPower     // the default
config.power = .onlyWhileCharging   // background wakes also wait for the charger
config.power = .unrestricted
config.power = .custom { conditions in
    conditions.isBackgroundWake && !conditions.isCharging ? .pause : .run
}
```

- `.pauseOnLowPower` pauses every pass when the device is seriously or critically hot, on the charger too: at `ProcessInfo.ThermalState.serious` Apple asks apps to stop or defer work. In Low Power Mode it pauses only the passes PoolKit starts itself (resumed work, the pass on activation and background wakes): a pass your app starts, with `index()` or `indexContinuingInBackground`, runs, and so do your own `readText(in:)` and `readFaces()`.
- `.onlyWhileCharging` runs only on external power, and pauses there as the default does.
- `.unrestricted` never pauses; the system still slows a hot device.
- `.custom` gets `PowerConditions`: `isLowPowerModeEnabled`, `thermalState`, `isCharging`, `remaining` and `origin`, who started the pass (`.app`, `.poolKit` or `.backgroundWake`; `isBackgroundWake` reads it). It runs often and on any thread, so keep it quick.

A pass that pauses stops after the batches in flight, keeps what it embedded, and returns its `IndexSummary` with `paused` set to the reason. `status` stays `.paused(reason, progress)` until the next pass. Search keeps working on what is indexed. While the app stays active, PoolKit goes on by itself once the device no longer calls for the pause: when it has cooled, when Low Power Mode is off for a pass PoolKit started, or, on iOS and visionOS, when the charger is plugged in. Those are the changes PoolKit watches, so a `.custom` rule is asked again at each of them and at the next activation, not when something else it depends on changes. While the app is away, it goes on at the next activation (`resumesUnfinishedWork`). With `keepsCurrent` on, a wake goes on too. Or call `index()` again.

On iOS and visionOS PoolKit learns whether the device charges from UIKit's battery state, so it turns on `UIDevice.isBatteryMonitoringEnabled`.

## A first index the person starts

On iOS 26 and later, a first index can keep running after the person leaves your app, with its progress shown under your app's name, where they can also stop it. Start it from their action, such as a button:

```swift
Button("Index my photos") {
    Task { try await photos.indexContinuingInBackground(title: "Indexing your photos") }
}
```

Add `$(PRODUCT_BUNDLE_IDENTIFIER).pool.index.*` to `BGTaskSchedulerPermittedIdentifiers` in the Info.plist; a missing entry throws `scheduling.missing_info_plist_entry`, which names it.

- The system shows `title` under your app's name. `subtitle` defaults to how far the index is, as "1,200 / 8,000", which PoolKit keeps current; pass your own text to show that instead.
- The system's progress counts each photo three times, as it is listed, as the listing is saved and as it is embedded, so with the Photos library it moves from the first second, keeps moving while the listing is saved, and its end is known before the listing starts. The model loads while the library is listed, unless no photo is left to embed and the library says only what changed; waiting on it moves the progress once a second. The system stops first the tasks that show little progress.
- Away from your app it runs slower, on the share of the Neural Engine and the CPU the system gives a continued task. On an iPhone 17 Pro Max that embedded 99 photos a second in front, a first index ran at about 60 a second for the first minutes away and 22 to 28 a second from the seventh minute on: about half the rate in front, then a quarter, with the phone cool. Back in front it runs at the full rate again.
- The model starts loading as soon as the call does, while the person is still in your app. A model load that has to start after they have left may not finish, and then nothing is embedded until the app is open again.
- It returns when the pass ends, as `index()` does, and `status` follows it the same way.
- When the system has no room to start it now, the pass runs as `index()`, while the app is open.
- When the person stops it, or the system takes the time back, the pass stops after the batches in flight and the call throws `indexing.cancelled`. What it saved stays; the next `index()` goes on from there.
- The system ends a task whose progress stands still as stuck, after 30 seconds to over 2 minutes (seen on iOS 27.2.1). On iPhone that leaves a "Task failed" card under your app's name, which stays until the person taps it. So while a pass works, including one the call waits behind, PoolKit moves the system's progress every 10 seconds, by too little for the person to see. A pass works while it lists the library, loads a photo or gives up on one, or saves a batch; a step after the embedding, such as sorting photos into categories, still counts. When no pass does any of that for 2 minutes, a model load included, the pass is stuck: PoolKit stops it and ends the task as not finished, which shows no failure. The call throws `indexing.cancelled`, and the work left goes on as unfinished work (`unfinished`): while the app is open after a short wait, otherwise the next time it is active.
- Closing the app in the app switcher ends it without telling the app. Reopening, a background wake or the next call goes on.

A pass the power setting pauses (heat, the charger rule or the app's own rule; Low Power Mode does not, since this is the app's pass) returns with `paused` set and ends the system's task as not finished. The system then takes its progress away within about a second and shows no failure (seen on iPadOS 27.2.1), so the person is not told. The app learns of it from the summary's `paused` and from `status`, `.paused(reason, progress)`, and telling the person is its choice, for example with a local notification. The work left goes on the next time the app is active, or as soon as the pause lifts while it is open (`resumesUnfinishedWork`); with `keepsCurrent` on, a background wake goes on too.

Before iOS 26, and on visionOS and macOS, the call does not exist. Call `index()` while the app is open and call `setKeepsCurrent(true)`, so wakes and the next opening go on from where it stopped.

## In the background

On iOS and visionOS, PoolKit keeps the index current from the background once your app opts in:

```swift
// Once, before the app finishes launching: in App.init or application(_:didFinishLaunchingWithOptions:).
try photos.registerBackgroundTasks()

// Where the person turns it on. The choice is remembered across launches.
try await photos.setKeepsCurrent(true)
```

The app's Info.plist lists `$(PRODUCT_BUNDLE_IDENTIFIER).pool.maintenance` under `BGTaskSchedulerPermittedIdentifiers` and `processing` under `UIBackgroundModes`. A missing entry throws `scheduling.missing_info_plist_entry`, which names it.

While it is on:

- PoolKit asks the system for a wake while the device is idle: the first no sooner than 15 minutes after you turn it on, and the next after every wake. A wake first removes what left the library, then indexes the photos on the device and goes on with a `readText` call that was cut short. It never downloads from iCloud, and waits for the charger while more than 500 photos on the device are left; photos only in iCloud do not count. A wake that pauses keeps the iCloud count from the last pass that reached every photo; one that stops at `limit` before every photo keeps that count, less the photos it indexed, or the photos it found only in iCloud if those are more.
- The index is also brought up to date each time the app becomes active. When the person leaves the app during that pass, it finishes in the short time the system grants, or stops before the app is suspended. The next activation or wake resumes it.
- `keepsCurrent` says whether it is on, and `lastBackgroundPass` what the last wake did: the `date` it started, its `outcome` (`.finished`, `.interrupted`, `.deferred(code:)` or `.failed(code:)`) and the index's `progress` after it. A wake is saved as `.interrupted` before it starts work, so one that is still running, that the system ended or that was killed reads that way, with the progress from before it.

`setKeepsCurrent(false)` cancels PoolKit's own request and stops a wake or an activation pass that runs. It returns once that work has ended, so nothing it started indexes after the call. Your app's own background task ids are never touched.

What to expect from the system:

- PoolKit keeps one index current per app. `registerBackgroundTasks()` for a second directory throws `scheduling.registration_refused`.
- While Background App Refresh is off, and always in the Simulator, `setKeepsCurrent(true)` throws `scheduling.unavailable`. The choice is kept, so the next launch asks again.
- A Mac has no scheduler: both calls throw `scheduling.unavailable` there. Call `index()` from your own task instead.

A pass is safe to stop at any point, so a wake that expires loses nothing: the next one resumes.

PoolKit keeps its own files in the config's directory readable and writable while the device is locked, once it has been unlocked after starting. Before that first unlock the index cannot be opened, and a call throws `protected_data`, which is retryable: nothing changed, so call again after the person unlocks the device. `setKeepsCurrent(_:)` throws it too, and changes nothing.
