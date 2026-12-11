# Errors

Every PhotoIndex call throws PhotoIndexError: a stable code to branch on, whether a retry can work, and what to do. This page lists every code.

Every `PhotoIndex` call throws one type, `PhotoIndexError`, with a stable `code` to branch on or log, `isRetryable`, and a `suggestion` that says what to do.

```swift
do throws(PhotoIndexError) {
    try await photos.index()
} catch {
    // `error` is a PhotoIndexError because the `do` names the type it throws.
    print(error.code, error.suggestion)
    if error.isRetryable { /* the same call can work later without a change */ }
}
```

The error keeps the failing piece's own error whole, so a `switch` reaches the detail when the code is not enough:

```swift
do throws(PhotoIndexError) {
    _ = try await photos.search(query)
} catch {
    switch error {
    case .source(.access(.notDetermined)):
        // Ask for Photos access, then search again.
        break
    case .search(.indexing(let progress)):
        print("\(progress.embedded) of \(progress.total) photos have vectors")
    default:
        print(error.suggestion)
    }
}
```

A later PoolKit can add a case to `PhotoIndexError` and to the errors it wraps, so a `switch` over one ends in `default`, as here, or `@unknown default`.

`isRetryable` is true when the same call can work later with nothing changed: a network failure, a cancellation, an index that is still filling.

`isCancellation` is true for every code that ends in `.cancelled`, whichever piece stopped, so one check tells a cancellation from a failure:

```swift
do throws(PhotoIndexError) {
    try await photos.index()
} catch {
    // The person left the screen or the task was cancelled: show nothing.
    guard !error.isCancellation else { return }
    show(error)
}
```

`recoverySuggestion`, from `LocalizedError`, is the same sentence as `suggestion`.

A directory that cannot be written to, `model.unwritable` or `people.unwritable`, is not retryable: free space or a different directory has to come first. Another process that holds the people file without finishing is `people.locked`, which is retryable.

## What to show the person

`suggestion` and `localizedDescription` are written for you, the developer, and name calls such as `prepare()`. What the person reads is your app's to word, from the code:

| Codes | What to show |
|---|---|
| Any code where `isCancellation` is true | Nothing: the person, your app or the system stopped it, or PoolKit stopped a first index that was stuck. |
| `source.access_not_determined` | Your request for Photos access. |
| `source.access_denied`, `source.access_restricted` | That search needs access to their photos, with a way to Settings for `access_denied`. |
| `model.download_failed`, `download.failed`, any `.download_failed` | That the download needs a network, and a way to try again. |
| `protected_data` | That they need to unlock the device; call again once they have. |
| `search.indexing`, `search.not_indexed`, `index.indexer_running` | The indexing progress, not an error. |
| `model.unwritable`, `index.storage`, `people.unwritable` | That the device is short of storage. |
| `picture.*` | A placeholder in place of the picture. |
| `people.changed` | The people list read again; the person tries the edit again. |
| `people.name_taken`, `people.name_in_use` | That someone already has that name, with merging into them as the way forward for `name_taken`. |
| Anything else | A general "Something went wrong" message. Log `code` and `suggestion`, which say what your app should change. |

## Common cases

- **Before the first `prepare()`**: a call that needs the model throws `model.not_installed`. Call `prepare()` first. A config built without `installMissing` throws the same code as `.installsNothing`: it installs nothing, so put the model's files in its directory.
- **No Photos access yet**: `index()` and `search` both throw `source.access_not_determined`. Ask for access, then call again; it is not retryable, since nothing changes until your app asks.
- **In an alert or a log**: `error.localizedDescription` is the suggestion followed by the code, such as "Ask the person for access to their photos, then call again. (source.access_not_determined)". It never carries album or person names, photo ids or paths.
- **Searching an index that is still filling**: a text or similar-photo query without `allowPartial` throws `search.indexing` while photos still wait for a vector. It throws `search.not_indexed` when no photo has a vector and nothing is indexing. `search(_ text:limit:)` sets `allowPartial` for you.
- **Another process is indexing**: `index()` throws `index.indexer_running`. So does a search that has to remove photos the person stopped sharing while a pass holds the index. A second `index()` on the same `PhotoIndex` joins the next pass instead; see [Indexing and progress](doc:Indexing).
- **The device has not been unlocked since it started** (iOS and visionOS): a call throws `protected_data`. Call again after the person unlocks it.
- **Background work**: `registerBackgroundTasks()` and `setKeepsCurrent(_:)` throw `scheduling` codes, such as `scheduling.missing_info_plist_entry` for an Info.plist entry that is not there; see [Indexing and progress](doc:Indexing#In-the-background).
- **People**: a query that names someone throws `not_supported` until `config.faces` is set, and `people.unknown_person` for a name nobody goes by or a group id that has gone since `people()` listed it. An edit made from a `PersonSummary` read before the people changed throws `people.changed`; read `people()` again. See [People](doc:People).
- **A source that needs full access**: `access_limited` comes from a photo source that cannot read a selection. The Photos source reads [selected photos](doc:LimitedAccess) and does not throw it for reading.

## Every code

A code is `<piece>.<reason>`, and "Case" is the Swift case a `switch` matches, written without the values it carries: `.search(.indexing)` is matched as `.search(.indexing(let progress))`. This list is made from PoolKit's source: every code a `PhotoIndexError` of this version can hold. `index()` throws a refused Photos access as `source.access_*`, never `indexing.source.access_*`, and every stop as the case `.indexing(.cancelled)`.

### model

- `model.unknown`: Use a model from SearchModel.catalog. Case `.model(.unknown)`.
- `model.not_installed`: Call prepare() before indexing or searching. Case `.model(.notInstalled)`.
- `model.download_failed` (retryable): Check the network and call prepare() again. Case `.model(.downloadFailed)`.
- `model.checksum_mismatch` (retryable): Call prepare() again to fetch the damaged file anew; with no installMissing, put an intact copy in the model directory. Case `.model(.checksumMismatch)`.
- `model.unwritable`: Give the config a directory and a model directory the app can write to, with free space. Case `.model(.unwritable)`.
- `model.load_failed`: Delete the model's folder in the config's model directory, then call prepare(); with no installMissing, put the files back yourself. Case `.model(.loadFailed)`.
- `model.conversion_failed`: Check the model folder you brought. Case `.model(.conversionFailed)`.
- `model.invalid_argument`: Pick a model and backend the config can run. Case `.model(.invalidArgument)`.
- `model.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.model(.cancelled)`.
- `model.not_installed`: This config installs nothing: put the model's files in its directory, or pass installMissing. Case `.installsNothing`.

### index

- `index.storage`: Check free space and that the config's directory is writable. Case `.index(.storage)`.
- `index.newer_index`: A newer build made this index; update the app or give it another directory. Case `.index(.newerIndex)`.
- `index.indexer_running` (retryable): Wait for the running pass to end, then call again. Case `.index(.indexerRunning)`.
- `index.io`: Check that the config's directory is writable. Case `.index(.io)`.
- `index.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.index(.cancelled)`.
- `index.unknown_name`: Use one of the names the error lists as known. Case `.index(.unknownName)`.
- `index.ambiguous_album`: Name the album by one of the ids the error lists. Case `.index(.ambiguousAlbum)`.

### indexing

- `indexing.storage`: Check free space and that the config's directory is writable. Case `.indexing(.index(.storage))`.
- `indexing.newer_index`: A newer build made this index; update the app or give it another directory. Case `.indexing(.index(.newerIndex))`.
- `indexing.indexer_running` (retryable): Wait for the running pass to end, then call again. Case `.indexing(.index(.indexerRunning))`.
- `indexing.io`: Check that the config's directory is writable. Case `.indexing(.index(.io))`.
- `indexing.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.indexing(.index(.cancelled))`.
- `indexing.unknown_name`: Use one of the names the error lists as known. Case `.indexing(.index(.unknownName))`.
- `indexing.ambiguous_album`: Name the album by one of the ids the error lists. Case `.indexing(.index(.ambiguousAlbum))`.
- `indexing.source.access_not_determined`: Ask the person for access to their photos, then call again. Case `.indexing(.source(.access(.notDetermined)))`.
- `indexing.source.access_denied`: The person refused access to their photos; they can allow it in Settings. Case `.indexing(.source(.access(.denied)))`.
- `indexing.source.access_restricted`: Access to photos is restricted on this device. Case `.indexing(.source(.access(.restricted)))`.
- `indexing.source.access_limited`: This source needs full access to the photo library; the Photos source reads selected photos too. Case `.indexing(.source(.access(.limited)))`.
- `indexing.source.unreadable`: Check that the photos are there and readable. Case `.indexing(.source(.unreadable))`.
- `indexing.source.not_answering` (retryable): Ask the person to answer the system's question about the folder, then index again. Case `.indexing(.source(.notAnswering))`.
- `indexing.source.unknown_source`: Index a source the config holds. Case `.indexing(.source(.unknownSource))`.
- `indexing.photo_labeler.unreadable`: Call prepare() to fetch the category files again; with no installMissing, put intact ones in the model directory. Case `.indexing(.photoLabeler(.unreadable))`.
- `indexing.photo_labeler.download_failed` (retryable): Check the network and call prepare() again. Case `.indexing(.photoLabeler(.downloadFailed))`.
- `indexing.photo_labeler.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.indexing(.photoLabeler(.cancelled))`.
- `indexing.screenshot_labeler.unreadable`: Call prepare() to fetch the category files again; with no installMissing, put intact ones in the model directory. Case `.indexing(.screenshotLabeler(.unreadable))`.
- `indexing.screenshot_labeler.download_failed` (retryable): Check the network and call prepare() again. Case `.indexing(.screenshotLabeler(.downloadFailed))`.
- `indexing.screenshot_labeler.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.indexing(.screenshotLabeler(.cancelled))`.
- `indexing.cancelled` (retryable): The pass stopped and lost nothing saved; index() again resumes from the last saved batch. Case `.indexing(.cancelled)`.

### search

- `search.invalid_query`: Give the search text, a photo to search like, or a filter; blank text searches nothing. Case `.search(.invalidQuery(.empty))`.
- `search.invalid_query`: Set the query's limit from 1 to 10,000, and a job's newest to 1 or more. Case `.search(.invalidQuery(.limitOutOfRange))`.
- `search.invalid_query`: Set the query's offset from 0 to 100,000. Case `.search(.invalidQuery(.offsetOutOfRange))`.
- `search.invalid_query`: Drop one of the filters that rule each other out. Case `.search(.invalidQuery(.conflict))`.
- `search.invalid_query`: Set the query's from before its to, which is exclusive. Case `.search(.invalidQuery(.fromNotBeforeTo))`.
- `search.invalid_query`: Leave blank words out of the query's words. Case `.search(.invalidQuery(.blankWord))`.
- `search.invalid_query`: Rank by words only with search text and relevance order. Case `.search(.invalidQuery(.hybridWithoutRankedText))`.
- `search.invalid_query`: Fix the query's point, box or radius. Case `.search(.invalidQuery(.invalidRegion))`.
- `search.invalid_query`: Fix the query's areas. Case `.search(.invalidQuery(.invalidAreas))`.
- `search.not_indexed` (retryable): Call index() first; search once photos have vectors. Case `.search(.notIndexed)`.
- `search.indexing` (retryable): Wait for index() to finish, or set allowPartial on the query. Case `.search(.indexing)`.
- `search.not_found`: Search like a photo the index holds. Case `.search(.notFound)`.

### download

- `download.failed` (retryable): Check the network and try again. Case `.download(.failed)`.
- `download.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.download(.cancelled)`.

### category

- `category.unreadable`: Call prepare() to fetch the category files again; with no installMissing, put intact ones in the model directory. Case `.category(.unreadable)`.
- `category.download_failed` (retryable): Check the network and call prepare() again. Case `.category(.downloadFailed)`.
- `category.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.category(.cancelled)`.

### places

- `places.download_failed` (retryable): Check the network and try again. Case `.places(.downloadFailed)`.
- `places.unverified_archive`: Give the archive's SHA-256 with its address. Case `.places(.unverifiedArchive)`.
- `places.failed`: Install the place files again. Case `.places(.failed)`.
- `places.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.places(.cancelled)`.

### source

- `source.access_not_determined`: Ask the person for access to their photos, then call again. Case `.source(.access(.notDetermined))`.
- `source.access_denied`: The person refused access to their photos; they can allow it in Settings. Case `.source(.access(.denied))`.
- `source.access_restricted`: Access to photos is restricted on this device. Case `.source(.access(.restricted))`.
- `source.access_limited`: This source needs full access to the photo library; the Photos source reads selected photos too. Case `.source(.access(.limited))`.
- `source.unreadable`: Check that the photos are there and readable. Case `.source(.unreadable)`.
- `source.not_answering` (retryable): Ask the person to answer the system's question about the folder, then index again. Case `.source(.notAnswering)`.
- `source.unknown_source`: Index a source the config holds. Case `.source(.unknownSource)`.

### not_supported

- `not_supported`: Leave this part out of the call, or set up what the message names; PhotoIndex does not do it with this config. Case `.notSupported`.

### watch

- `watch.unmeasured_bar`: This search model has no measured bar for .strict, .standard or .loose: watch with .minimumScore(_:). Case `.unmeasuredBar`.

### protected_data

- `protected_data` (retryable): Call again once the person has unlocked the device. Case `.protectedData`.

### scheduling

- `scheduling.missing_info_plist_entry`: Add &lt;value> to &lt;key> in the app's Info.plist. Case `.scheduling(.missingInfoPlistEntry)`.
- `scheduling.registration_refused`: Call registerBackgroundTasks() once, before the app finishes launching. Case `.scheduling(.registrationRefused)`.
- `scheduling.unavailable` (retryable): Background work is off for the app (Background App Refresh) or not available here; index in the foreground. Case `.scheduling(.unavailable)`.
- `scheduling.not_permitted`: Call registerBackgroundTasks() before the app finishes launching; it checks the task id's Info.plist entries. Case `.scheduling(.notPermitted)`.
- `scheduling.too_many_pending` (retryable): Cancel some of the app's own pending background requests. Case `.scheduling(.tooManyPending)`.
- `scheduling.rejected` (retryable): Try again later. Case `.scheduling(.rejected)`.

### picture

- `picture.missing`: Show the photo no more: its source no longer has it, or the person no longer shares it. Case `.picture(.missing)`.
- `picture.not_on_device` (retryable): Load it again on a network, or show a placeholder. Case `.picture(.notOnDevice)`.
- `picture.timed_out` (retryable): Try again; the source did not answer in time. Case `.picture(.timedOut)`.
- `picture.cancelled` (retryable): It was cancelled; call it again to carry on. Case `.picture(.cancelled)`.
- `picture.unreadable`: Check that the photo is there and readable. Case `.picture(.unreadable)`.
- `picture.not_answering` (retryable): Ask the person to answer the system's question about the folder, then try again. Case `.picture(.notAnswering)`.
- `picture.invalid_size`: Ask for a size of at least one pixel each way, in pixels: a view's size times the screen's scale. Case `.invalidPictureSize`.

### people

- `people.name_taken`: Someone already goes by that name: merge into them to say these faces are them too, or pick another name. Case `.people(.nameTaken)`.
- `people.name_in_use`: Someone else goes by that name: pick another, or merge the two people. Case `.people(.nameInUse)`.
- `people.changed` (retryable): What the edit was about changed since it was read: read people() again, then call again. Case `.people(.changed)`.
- `people.nothing_to_undo`: There is nothing left to take back. Case `.people(.nothingToUndo)`.
- `people.unknown_person`: Name someone people() lists. Case `.people(.unknownPerson)`.
- `people.invalid`: Leave this edit out: the record of people cannot take it. Case `.people(.invalid)`.
- `people.store_unreadable`: Move the people file aside to start empty; nothing in the index is lost. Case `.people(.storeUnreadable)`.
- `people.unwritable`: Give the config a directory the app can write to, with free space. Case `.people(.unwritable)`.
- `people.locked` (retryable): Another process is saving people and has not finished: call again in a moment. Case `.people(.locked)`.

### faces

- `faces.unreadable`: Install the face model again, or point the face setup at the folder that holds it. Case `.faces(.unreadable)`.
- `faces.read_failed` (retryable): Call readFaces() again: the photo stays unread until then. Case `.faces(.readFailed)`.
