# Privacy

What stays on the device, and the little that goes over the network.

- **Photos stay with your app.** PoolKit reads pixels only through the photo source in your config, `config.photoLibrary`. PoolKit never sends photos, vectors, search queries or results anywhere.
- **Downloads.** PoolKit downloads its model and place files once, from pool.day, GitHub or Hugging Face, checked by SHA-256. These requests carry no content from the device.
- **Photos in iCloud.** For a photo that is not on the device, PhotoKit downloads it from the person's own iCloud when a pass, or reading faces or text, asks for its picture. PoolKit asks for a copy at the size it reads, and for the photo's own file only when that copy is too small. That is Apple's transfer within the person's account; PoolKit uploads nothing.
- **Only what the person shares.** Search shows only photos the person lets your app read now. Photos they stopped sharing leave the index before the next search or pass, with everything read from them. They are removed as rows; their bytes may stay in the file's free pages until SQLite reuses them.
- **Your folders.** PoolKit keeps what it makes in the directory you give the config: the index, the people record, the place files, the thumbnails, the record of unfinished work, `background.json` once you use `setKeepsCurrent(_:)`, and their lock files. The model files and the photo categories file go there too, unless you give `standard(directory:modelDirectory:)` a model directory of their own (see [Share the model between your apps](doc:Models#Share-the-model-between-your-apps)); they then live there with their lock file, apart from the index. Deleting the directory removes the index and everything about the person's photos; a separate model directory holds nothing about the person, and is removed by deleting it too. On iOS and visionOS, a model download that finishes while nothing waits for it, and a stopped download's resume data, are kept in `Caches/<bundle id>.pool.downloads` until a download asks for them. The other exception is the License Check's record and its lock file, below.
- **Indexing starts again by itself.** A pass that stops before it is done goes on without your app asking: after a kill, a crash or a dead battery the next time the app is active, and after your app cancels it, or the person stops it from the system's progress, after a short wait while the app is open. To keep a stopped pass stopped, set `config.resumesUnfinishedWork = false`; then PoolKit goes on with nothing by itself, though with `setKeepsCurrent(_:)` on it still runs its background wakes and a pass each time the app becomes active. See [Stop and resume](doc:Indexing#Stop-and-resume).
- **Backups.** On iOS and visionOS, PoolKit marks what it makes in the directory to be left out of device backups: the index with its photo ids and vectors, its lock files, the model files, the place files and the category head. It does this when `prepare()` runs and whenever it writes the index. It never marks the directory itself or the people record, which are yours to decide. After a restore, the device has no index, model or place files: call `prepare()` again (do it at every launch, since it fetches only what is missing), install the places again, and the next pass indexes the library anew. On a Mac nothing in the directory is marked, and the index is backed up like any other file.
- **Profile.** `profile(_:)` and `fit(of:)`, experimental and not yet calibrated in 0.6.0, read the index on the device and send nothing. What a person approves in a review leaves the device only when your app sends it. See [Profile](doc:Profile).
- **No usage data.** PoolKit has no account and sends no analytics or usage counts. With a publishable key, the License Check below is the one report it makes. The `pool` command-line tool is separate: it records anonymous usage counts of its own commands, which a person can turn off with `pool telemetry disable`.
- **License Check.** Only when you set a publishable key, and never in Debug builds, the Simulator, unit tests, an app extension or another process that is not an app bundle (a command-line tool without a bundle identifier checks only when you name its app with `config.appID`), PoolKit sends your key, your app's bundle identifier and a random install ID, at most once a day and once a month after a success. Never photos or anything about them. The check's record, which holds the install ID, a fingerprint of the key and how the last check went, is, with its lock file, all that PoolKit keeps outside your directory, in `Application Support/<bundle id>/PoolKit`, so every index of the app counts as one device. A process without a bundle identifier keeps it in the config's directory instead. PoolKit leaves it out of backups on iOS, on visionOS and on a Mac, so a restored device makes a new one. [Terms, section 8](https://pool.day/sdk/terms#8-data-and-privacy) has the details.

- **One undocumented Core ML option.** On the M6 and A20 Pro, PoolKit sets a Core ML compile option Apple does not document, which may load models faster; see [Models and downloads](doc:Models#A-compile-that-may-be-faster-on-the-M6-and-A20-Pro). It is on unless your app turns it off with `config.fasterNeuralEngineCompile = false`. An undocumented option can draw questions in App Store review. It sends nothing anywhere.

## App Store privacy answers

With a publishable key set, answer App Store Connect's privacy questions for PoolKit's License Check this way:

| Question | Answer |
| --- | --- |
| Data type | Identifiers → Device ID |
| Linked to the person's identity | No |
| Used for tracking | No |
| Purpose | App Functionality |

PoolKit's privacy manifest declares the same. The install ID is random, made on the device, and a new one is made when the app's data is deleted. Mention the License Check in your own privacy notice.

Without a key, PoolKit collects nothing. Its privacy manifest is the same in every app, so Xcode's privacy report still lists the Device ID for PoolKit. Answer App Store Connect from what your app actually sends: without a key, PoolKit adds nothing to it.
