# PoolKit

This package is PoolKit, `ram-company/pool-kit`: Pool's on-device search engine and the photo sources around it. Hosts depend on the package's products: the Pool app takes `SearchEngineKit` and `IndexingPipelineKit`, and the `pool` command-line tool (`ram-company/pool-cli`) builds every module for macOS. The code on interfaces macOS does not document is a package of its own, `ram-company/pool-kit-spi`.

## Layout

```text
Engine/IndexingPipelineKit/Sources  Generic at-least-once indexing pipeline, EngineLog, and CoreMLModelConfiguration,
                                    the one place every MLModelConfiguration in this package is made
Engine/SearchEmbeddingKit/Sources   Embedding, vectors, SigLIP 2 model loading and classification (no GRDB or macros;
                                    PoolModelsSigLIP depends on this target alone, and SearchEngineKit re-exports it)
Engine/SearchEmbeddingKit/Resources The tokenizer; weights are downloaded
Engine/SearchEngineKit/Sources      The search index and search (re-exports SearchEmbeddingKit)
Engine/Sentencepiece                The prebuilt tokenizer library (iOS, visionOS, their simulators, macOS)
Sources/PoolSources                 Interface: AssetSource and its values, the photo record, traits, Coordinate,
                                    PhotoKind, SourceError, ImageFailure, the image sizing rules, VideoSampler;
                                    LibraryChange (a change to a library as a value; `AssetSource` lists the kinds a
                                    source makes and the albums it changes), ChangeOutcome with the inverse
                                    that takes it back, LibraryState and `settled(against:)`, the one rule every
                                    source settles a change by, ChangeFailure; SourceChanges, what a source's history of
                                    changes says since a saved position; ImageLoading (what a source asks of
                                    whatever loads its pictures, bytes and video files, with preheating) and its
                                    requests; ThumbnailStore, ThumbnailKey, ThumbnailFraming with its sizing rules,
                                    ImageMemoryPolicy. ChunkedListing (`package`) hands over a listing in runs, newest first,
                                    with the photos selected by ListingStart read ahead of the rest. DurableFile (`package`)
                                    writes a small file whole (partial name, F_FULLFSYNC, rename, folder sync): unfinished
                                    work, background.json, the people file and the License Check record.
Sources/PoolPhotoLibraryInternals   Interface: PhotoLibraryInternals, what the Apple Photos source asks of
                                    interfaces macOS does not document, on PhotoKit; PhotoLibrarySignature
Sources/PoolFolderSource            Implementation: a folder of images and videos (each file's size, a folder that does not answer left out)
Sources/PoolPhotoLibrary            Implementation: the Apple Photos library on PhotoKit (a photo's content type and
                                    added date from OS 26), full or the person's selection (`limited`, iOS and visionOS; changes and
                                    the internals need full access), the selected-photos picker (links PhotosUI there),
                                    and every kind of change to it, one change block each; each photo's bytes, every resource summed
                                    (`PHAssetResource.dataSize`, OS 27 only); Photos' history of changes
                                    under full access (the saved position is the archived token after a byte for the fields its listing read);
                                    The first listing returns the newest photos first in runs of 256, then 1,024. Date, kind and
                                    favourite predicates can fetch up to 4,096 priority photos ahead of the listing.
                                    The source shares its content signature format with pool-kit-spi. For iCloud photos, jobs use
                                    public Photos APIs to request an image at the job's size. They fetch the file only if that
                                    image is too small.
                                    A network failure or timeout ends the request. With `fetchesFromICloud` off the source fetches
                                    nothing from iCloud: not for indexing, jobs or creators, nor to show a picture or a frame.
Sources/PoolSourcesTesting          InMemoryAssetSource, a fake source for tests and previews; ChangeableSource, one
                                    that makes changes to photos and albums held in memory; SharingSource, one whose person
                                    changes which photos they share; FixedImageLoader, which records what it is asked;
                                    InMemoryThumbnailStore. RunsSource (`package`) lets tests pause or fail a listing between runs.
Sources/PoolFaces                   Interface: FaceReading (a whole image in, faces with their vectors out: the seam any
                                    lab's model sits behind, its own detector included) and FaceGrouper (one model's vectors
                                    and what the person said, as FaceLabels, in; groups out; it may fail, and
                                    GroupingError says whether the index or the grouper did); FaceEmbedder and FaceEmbedders,
                                    FaceVector and its unit length, FacePhoto, a face's box, anchor and stored record,
                                    FoundFace, FaceGate, FaceModelError, FacePoints (the five points a face is aligned by,
                                    and the crops drawn from them)
Sources/PoolFacesVision             Implementation: FaceReader, which finds a photo's faces with Vision's public requests, and
                                    VisionFaceReader, FaceReading on it with an embedder, reads taking turns (cores less four)
Sources/PoolFacesCoreML             Implementation: the open face model on Core ML with its catalog, folder layout,
                                    completion mark and manifest (FaceModel)
Sources/PoolFaceGrouping            Implementation: FaceGrouping, exact and order-independent, and PoolFaceGrouper, FaceGrouper
                                    on it with a FaceGate deciding which faces form groups and which may only join one; People,
                                    who is in which photo, worked out each time from an index's PeopleIndex, a PeopleRecord and
                                    the names a source gives (decisions found again by anchor, regrouping through any FaceGrouper
                                    with a stored digest, likenesses), and FaceRecord.shotScore, which faces make the best pictures
Sources/PoolFacesTesting            MadeUpFaces (seeded vectors) and FixedFaceEmbedder, for tests
Sources/PoolPeople                  Interface: PeopleStore and its apply, PeopleRecord with its decisions, its checks
                                    and the one write function, Person, PeopleTarget, PeopleError, the name rules,
                                    PeopleNames (a name made terminal-safe, and its comparison key)
Sources/PoolPeopleFile              Implementation: JSONPeopleStore, the record as one JSON file under a lock
Sources/PoolPeopleTesting           InMemoryPeopleStore, and stores that let another writer in or fail a read, for tests
Sources/PoolThumbnailsFile          Implementation: FileThumbnailStore, PoolSources' ThumbnailStore: the most recently used in memory,
                                    bounded by decoded bytes; thumbnails up to 88 px as BGRA with LZFSE in one file of whole,
                                    self-checking records, with an index of one generation; one store per directory in a process,
                                    one writer across processes (flock); nothing written under 2 GB free; each photo's average
                                    colour, kept in its records; TinyThumbnailTable, the 48 px table, only with
                                    `Limits.tinyThumbnails` (off by default, as in the Pool app, for memory)
Sources/PoolSearch                  Interface: PhotoQuery and its filters, QueryError, ResolvedPlace, BoundingBox
                                    and Area with their exact region tests, parsing a point or a box, SearchResults, Match
                                    and its Reason (a fact the index holds that put a photo among the results),
                                    FilterCoverage, AreaCollection, AreaSearchOptions, AreaResult and AreaHit, IndexProgress, SimilarGroup;
                                    SearchIndex (what search reads from an index), PeopleLookup (who a `--person` name is),
                                    PersonRef, PersonPhotos, SearchError (search's own refusals, or the Failure it wraps);
                                    Interpretation (one search text, its Candidates with their ranges in the text, and the one
                                    projection `query(accepting:)`), InterpretationContext, QueryVocabulary, QueryInterpreting
Sources/PoolSearchScan              Implementation: Search (the index's filters, exact region tests, a streamed top-k scan
                                    of the vectors on Accelerate, hybrid fusion with words, `rankedByWordsWhenRead`, the one
                                    rule by which a plain text search turns that fusion on, excluded texts, near-duplicate
                                    folding, the reasons of a page's matches, the vector normalisation) and AreaSearch, generic over the Failure their index,
                                    people lookup and backend share; SimilarGrouping, photos handed over oldest first gathered into
                                    lookalike groups, each capped at a window from its first photo, holding one window's vectors
Sources/PoolSearchGrammar           Implementation: QueryInterpreter, a search text read by rules (a date grammar over the
                                    injected calendar, clock and hemisphere, and lexicons for kinds, negation, text cues,
                                    favourites, categories and sort) and by the names in a QueryVocabulary; English, German
                                    and Russian; limitedToMeasuredRules, which leaves certain only English dates, places and kinds.
                                    Its regression and sealed fixtures are the gate; the sealed ones are never edited
Sources/PoolSearchTesting           InMemorySearchIndex (no filters, never fails), FixedPeopleLookup and FixedQueryInterpreter, for tests
Sources/PoolDownloads               Interface: Downloader (a file to a temporary place, with the bytes that arrive on the way
                                    when it can say them, or a request's body, each with its HTTP status; and the events of a
                                    background session it owns, and whether its downloads wait for a network), DownloadPolicy, DownloadError, Checksum.sha256, ModelFolder
                                    (attempt folders, the completion mark and the one-step swap every model install uses)
Sources/PoolDownloadsURLSession     Implementation: URLSessionDownloader, the only adopter that names URLSession; it takes a
                                    session or a configuration; a narrow policy turns expensive networks off on every
                                    request, the standard one leaves the request's and the session's settings alone.
                                    `background(identifier:policy:)` downloads on the system's background session through
                                    Transfers, one per identifier in a process: a task carries its key, so a session made
                                    again finds the tasks of an earlier run; a file that finished with no one waiting is kept
                                    in Caches under the identifier until a download asks for it; a cancelled or failed
                                    task's resume data is kept beside it and used once; a background session waits for a network
                                    without a word, so `waitingForNetwork()` says when the network its policy allows is missing for a
                                    download, new or running (NWPathMonitor on the path the policy's requests get, cellular prohibited
                                    when expensive networks are, so Wi-Fi with cellular behind it is Wi-Fi; that path also needs Wi-Fi
                                    or a wire, since a VPN tunnel over cellular satisfies it; watched only while read)
Sources/PoolDownloadsTesting        CannedDownloader: fixed replies per URL, recorded requests, a failure or a cancellation
Sources/PoolModels                  Interface: SearchModel and its Runtime (`.external(signature:)` for a model run elsewhere),
                                    the catalog of on-device models, signatures as values, the models folder, ComputeUnits,
                                    ImageEncoding and EmbeddingBackend (each with its own Failure type), ModelError,
                                    TokenizerLoading (the tokenizers a host reads for a converted model), Embedding (a unit
                                    vector with its model's signature, and the cosine that compares two of one model)
Sources/PoolModelsSigLIP            Implementation: Pool's SigLIP 2 export through the engine. Models installs its files from
                                    the model manifest through a Downloader, asking for every missing file at once and
                                    placing each only once its checksum matches. The mark of a complete install lists its files: a whole
                                    install counts as one of the image model alone too, and an install of that alone never shrinks the mark.
                                    SigLIPBackend reads them from the data folder it is given (an image encoder needs the image model's
                                    files installed, a text all of them), and its `gpu` says when an encoder may run on the GPU: `.always` (a second encoder,
                                    and a copy that embeds while the Neural Engine compiles), `.standInInForeground` (only that copy,
                                    only in the foreground: in the background it takes no batch, and a memory warning lets it go) or
                                    `.never` (one encoder, on the Neural Engine in the engine's background mode); `init(in:usesGPU:)`
                                    means `.always` or `.never`; ScreenshotLabeler, the engine's screenshot head
                                    and zero-shot vote as a CategoryLabeling. Mac choices: the engine's file list is
                                    process-global, and the compute-unit mapping and the three-encoder default were measured
                                    on a Mac
Sources/PoolModelsCoreML            Implementation: models converted to Core ML (ConvertedModel: the pool-model.json manifest,
                                    the image and text models, the parity check, compile and copy of an install, the
                                    folder models in a data folder), its own Unigram and CLIP tokenizers (any other comes
                                    through TokenizerLoading), and ConvertedBackend. No third-party dependency. Mac choices:
                                    calibration times text in fresh processes (the host asks for it and runs them), text
                                    runs on the GPU until a calibration says otherwise, and the default order was measured
                                    on a Mac
Sources/PoolModelsTesting           FixedEmbedder: a backend that gives fixed vectors to photos and texts
Sources/PoolCategories              Interface: CategoryLabel, CategorySummary, CategoryGate (the album gate's numbers),
                                    CategoryLabeling (stored image vectors in, labels out), CategoryError
Sources/PoolCategoriesHead          Implementation: PhotoCategoryHead, the linear head over SigLIP 2 vectors on Accelerate;
                                    Pool's own weights file, fetched once through a Downloader from huggingface.co,
                                    pinned by revision, size and SHA-256, into a folder the host gives
Sources/PoolCategoriesTesting       FixedCategoryLabeler, for tests
Sources/PoolPlaces                  Interface: Places.Place, Places.key (how names compare), a country's names in every
                                    language and its two-letter code, PlaceOutline, PlaceSummary, PlacesError; PlaceLookup,
                                    CountryLookup and PlaceOutlining, the lookups the index store and the indexer call
Sources/PoolPlacesGeoNames          Implementation: the GeoNames place files and the outlines, offline: the install, which
                                    unpacks its tar in xz in this process (PlaceArchive), the gazetteer and its loader, the
                                    cached country names (Places.Countries) and PlaceOutlines
Sources/PoolPlacesTesting           FixedPlaceLookup: the nearest of a few places, and their countries
Sources/PoolIndex                   Interface: what a pass asks of an index, one protocol per job (IndexStore joins them),
                                    PeopleIndex and LibraryIndex for a host's people and library code, TextReading and
                                    PlaceLookupLoading (what a pass is handed), PowerPolicy with its presets, PowerConditions
                                    and IndexPause (when a pass may use the device), the index's values (IndexStatus,
                                    IndexSummary, IndexOptions and IndexJob, job summaries, progress, albums, events and
                                    their grouping rule), IndexError, and IndexingError, which wraps the Failure of what
                                    a pass is handed; IndexOptions keeps each count at the least a pass runs with as it is
                                    set (one local worker, one encoder, no remote worker), and `runJob` clamps its width the
                                    same way; QueryNameIndex and QueryNames, what a search text can name in an index;
                                    WatchIndex with Watch, WatchSensitivity and WatchMatch (watches, the photos waiting for them,
                                    each watch's inbox). LibrarySyncing.listingReach(source:) returns ListingReach (.none, .open
                                    with a date boundary and an optional expected count, or .whole).
Sources/PoolIndexSQLite             Implementation: PhotoStore, the index as one SQLite file through GRDB (an internal import),
                                    its migrations, and IndexLock, one indexer per index file across processes (flock).
                                    It is handed the country lookup, the categories a filter may name and the source that
                                    records creators. Its file names, migrations and SQL are the index's format on disk.
                                    A source's saved change position commits with the listing or the changes it covers.
                                    During a first listing, addListed inserts and updates rows without removing any. For each open
                                    listing, progress() includes the estimated number of photos still to come (at least one),
                                    so isComplete stays false. remaining() counts only stored rows. The store drops vectors
                                    and failures for photos whose rows have disappeared.
                                    A photo waits for the watches in the commit that stores its vector, while any watch is
                                    stored; inbox rows and the end of that wait commit together (`PhotoStore+Watches.swift`).
                                    A search scans vectors by row through `RowScanning` (`@_spi(PoolCLI)`, which `pool`'s adapter
                                    forwards) and asks ids only of the best; on a Mac the reading connections map the index.
                                    `progress()` counts located photos from the R*Tree, the photos listed so far with a coordinate.
                                    The store opens read-only for search (nothing made or migrated); `stopWriting()` ends a
                                    store's writing at once (SQLite's progress handler interrupts, the busy wait ends, later
                                    writes fail as cancelled). The lock is a file beside the index; PoolKit sets the file
                                    protection class on iOS and visionOS
Sources/PoolIndexTesting            InMemoryIndexStore tracks pending photos and job results. It filters by source and also
                                    by date, favourite and kind for the photos to embed first. InMemoryPeopleIndex holds faces,
                                    vectors and groups for PeopleIndex. FixedTextReader supplies text for tests.
Sources/PoolIndexPipeline           Implementation: Indexer<Failure>, the pass (library sync from a source's changes since
                                    its saved position, else a whole listing with the position asked before it; the local and remote lanes,
                                    one encoder per compute unit at once) and its jobs (runJob, creators, places, text, faces through a FaceReading,
                                    categories) on the IndexStore protocols, generic over what its collaborators throw.
                                    EarlyListing lets the first listing and embedding run together. Workers wait when they catch
                                    up and scan again from the top when listing ends. StatusGate prevents a return to listing
                                    status after embedding starts. Changes to the pixels invalidate any vector made from the old image.
                                    A vector with a value that is not finite is a failed embedding for a still and dropped for a frame.
                                    The feeder checks IndexOptions.startingWith before each page of 256. It embeds matches first,
                                    then the remaining photos, newest first. With IndexOptions.scope set, the pass embeds only
                                    photos matching that settled query, newest first, and stops there.
                                    With downloads enabled, face and text jobs process unread stills in runs of 1,000, newest run
                                    first. Each run reads local photos before iCloud photos. With alsoText, a face job reads unread
                                    text from the same image. PoolKit enables this when the index has read text or a text job is
                                    unfinished. Text reads leave two pool threads free on a phone and four on a Mac.
                                    WorkQueue. Defaults of 3 encoders and 16/48 workers are Mac measurements: PoolConfig's
                                    standard IndexOptions on iOS and visionOS has 1 encoder and 10/10 workers
Sources/PoolTextVision              Implementation: TextReader, PoolIndex's TextReading on Vision's RecognizeTextRequest
Sources/PoolLicensing               Interface: the License Check's values: PublishableKey (the key format table, its redacted
                                    description and fingerprint), LicensePlan, LicenseStatus, and LicenseTransport with
                                    LicenseReply, the one seam a host replaces the network through
Sources/PoolLicensingURLSession     Implementation: LicenseClient, `package`, made only by PhotoIndex (when the check never runs,
                                    an app id the server refuses included; the once-a-day and once-a-month rules as one
                                    LicenseState and its transition; `license.json` beside its lock file in the directory it is
                                    given, the one owner of the outcome) and URLSessionLicenseTransport (its own session: no cookies, cache or
                                    redirects). Tests fake the transport and the clock in their own target
Sources/PoolScheduling              Interface: BackgroundScheduler (register a task id at launch, submit and cancel a
                                    MaintenanceRequest, hear app activation, ask for time to wrap up before a suspension),
                                    BackgroundWake (expiry once, complete once), ContinuedProcessing with ContinuedRequest
                                    and ContinuedTask (work the person started that the system keeps running),
                                    SchedulingError, and BackgroundTaskEntries, the Info.plist check every adopter makes
Sources/PoolSchedulingBackgroundTasks Implementation, iOS and visionOS only (empty elsewhere; PoolKit links it there alone): the scheduler on
                                    BGTaskScheduler and BGProcessingTaskRequest, never asking for the network, and wrap-up time
                                    on UIKit's background task, and SystemContinuedProcessing on BGContinuedProcessingTask
                                    (iOS 26 only); the only module that imports BackgroundTasks
Sources/PoolSchedulingTesting       ManualScheduler and ManualWake: wakes, expiries and activations on demand, for tests;
                                    ManualContinuedProcessing and ManualContinuedTask
Sources/PoolProfile                 Public types for the experimental, uncalibrated Profile catalog, PhotoProfile and PhotoFit.
                                    ProfileReview and FitReview produce SharedProfile and SharedFit for sharing after user approval.
Sources/PoolProfileHead             Implementation behind PoolCLI SPI. Bundled SigLIP 2 scorers, evidence, index coverage
                                    and the tally that ranks an app's own items.
Sources/PoolKit                     Composition root. Re-exports PoolSources, PoolFaces, PoolPeople, PoolSearch, PoolDownloads,
                                    PoolModels, PoolCategories, PoolPlaces, PoolIndex, PoolLicensing, PoolScheduling and PoolProfile.
                                    PoolConfig lets a host replace the Photos source, the people
                                    store, the face setup (`faces`, none by default), the search model and its backend (SigLIP 2), the index (PhotoStore
                                    in the directory, opened on call), IndexOptions, the downloader on URLSession, the installed
                                    GeoNames places, Vision's text reader and both category labelers, with `standard(directory:)`
                                    as the default (`modelDirectory:` puts the model files in a folder of the app's choosing, which two
                                    of its apps may share; each keeps its own index; `searchesText: false` installs the image model alone and no
                                    category head, makes no labeler, and refuses every text in `ModelBackend.embed(text:)` and `watch`);
                                    nothing is read until a piece is used. On iOS and visionOS the standard setup indexes with
                                    one encoder on the Neural Engine, and in the foreground a GPU copy embeds until the model's first
                                    compile there ends (`.standInInForeground`, never in the background; the engine's screenshot
                                    classifier still takes Core ML's default units)
                                    and downloads only on networks that are not expensive, on the background session
                                    `<bundle id>.pool.downloads`, whose events the app hands to
                                    `handleBackgroundDownloadEvents(for:)`; on a Mac it keeps
                                    the Mac measurements, and installMissing fetches SigLIP 2 and the photo categories head.
                                    PhotoIndex is the app-level facade over PoolConfig. prepare() downloads without a lock.
                                    The standard install holds IndexLock on `install.lock` to mark the model complete and place
                                    the head. Once the image files are verified, the best-effort Neural Engine compile can overlap
                                    the remaining downloads. On success, prepare() waits for both, except on iOS and visionOS in the
                                    foreground, where it does not compile: the first pass starts on the GPU copy and compiles behind it.
                                    modelLoad tracks image encoder
                                    loads through ModelBackend. Overlapping prepare() calls on one model directory share one compile
                                    (`ModelInstallation.compiled`), which runs until it ends whoever leaves; a pass takes over a load
                                    a stopped pass left (`EncoderLoad`), and overlapping text calls share one text model load.
                                    listLibrary() saves metadata without loading a model and can run alongside prepare().
                                    locations(in:) reads coordinates and dates from the photos listed so far, without vectors.
                                    index() runs an Indexer pass over the photo library, then auto albums, with live IndexStatus.
                                    With `config.faces` and `indexOptions.readsFaces` (default `true`), the same writer then reads
                                    and groups faces under the pass's network and power rules. Setting `readsFaces` to `false`
                                    skips that stage so apps can call `readFaces()` separately. A background wake skips this stage.
                                    The pass records outstanding face work before clearing its index entry. A missing or unloadable
                                    face model leaves that work pending.
                                    `index(startingWith:)` prioritizes matching photos without limiting the pass. The writer checks
                                    the order before each page. Once adopted, the order survives cancellation, pauses and restarts
                                    in `UnfinishedWork.startingWith` until a pass succeeds or a later call replaces it.
                                    `index(in:)` (and `indexContinuingInBackground(title:subtitle:in:)`) lists the library and
                                    embeds only photos matching the query's filters, stopping there; optional face reading and
                                    resumption (`UnfinishedWork.scope`) stay scoped to that query without downgrading an unfinished
                                    library-wide pass, and `IndexProgress.isComplete` stays `false` while other photos remain unembedded.
                                    profile(_:) reads existing vectors on device. fit(of:) embeds the app's items and requires
                                    a completed prepare(). Both use SigLIP 2. Other PhotoIndex operations include
                                    pictures (PhotoIndex+Pictures: `thumbnail(for:fitting:)`, the `images(for:fitting:)` stream, a face's picture
                                    (`image(of:fitting:)`: FacePoints.portrait over the photo loaded once, capped and never stored), prefetch and
                                    `memoryPolicy` over `PoolConfig.thumbnails`, by default PoolThumbnailsFile in the directory's
                                    `Thumbnails` folder; one shared load per key; the person's selection checked before a stored
                                    picture is served and before a late one is kept), readText (the indexer's text job over the photos a PhotoQuery leaves in, in a writer run of
                                    its own that nothing joins, `indexOptions.localWorkers` photos in flight; creators and
                                    descriptions are not run), readFaces, people, person(containing:), faces(of:), name, reject and merge
                                    (PhotoIndex+People: the indexer's face job with `config.faces`, a FaceSetup of a reader and a
                                    grouper, then People.regroup, which also pays grouping a stopped run left owed; in `#if DEBUG`,
                                    reading faces logs a one-time notice that unoptimized Swift runs 10x+ slower than Release;
                                    `person(containing:)` resolves any `PersonFace` via anchor overlap to its current named person
                                    or listed unnamed group `PersonSummary`; edits go
                                    through `config.people` and are refused once what the app was shown has changed; a reject
                                    from a group nobody named records the face apart from the group's other faces and groups again at once;
                                    `faces`, the run's FaceStatus, listing, reading, grouping, done or failed, set only by the run that holds
                                    the directory's writer),
                                    search (PoolSearchScan's Search over only the photos the source says are readable: those it
                                    no longer shares are removed from the index first, through the writer, and a source that
                                    cannot say withholds its photos; people are resolved from `config.faces`' faces and the record, and refused without it; it reads through a read-only
                                    store; the plain text search, `search(text:)`, ranks by words too once the index holds read text, a
                                    `PhotoQuery` only when it sets `hybrid`; `text(of:)` reads one photo's text back), embeddings
                                    (`PhotoIndex+Embeddings.swift`: images' (in the encoder's batches) or a text's from the config's model, the image encoder
                                    loaded apart from a pass's and let go a minute after the last call; a photo's as the index holds it,
                                    read like `text(of:)`; an image's similarity to a few texts), similar groups
                                    (`PhotoIndex+SimilarGroups.swift`: a query's stills read once, oldest first, through SimilarGrouping;
                                    unshared photos leave first, and the grouping runs once more when any leave during the read), clean-up
                                    (`PhotoIndex+Cleanup.swift`: `byteSizes(of:)` through each source's `byteSizes`, only shared photos;
                                    `bestShot(in:)`, a favourite whose picture loads first, else Vision's aesthetics score on a 512-pixel picture
                                    loaded unstored), setup (`PhotoIndex+Setup.swift`: `modelDownload`, `modelLoad`, `status` and `faces` read
                                    together each time, stored nowhere; `running`), watches
                                    (`PhotoIndex+Watch.swift`: registered in memory per directory, stored at the start of the next
                                    pass, every pass's new photos scored against them after it, matches handed to handlers once the
                                    writer is let go, each match claimed once per process; bars per model in `WatchBars`), interpret (a search text read by PoolSearchGrammar against the index's QueryNames,
                                    cached until the next pass or removal, with only what the index can filter by left
                                    certain), IndexWriter (the one writer per index directory in the process: passes coalesce,
                                    one runs and one waits per caller and kind of summary; every write holds IndexLock in the config's directory; a stop rolls
                                    back and returns once the database is let go), StorageProtection (iOS and visionOS: the directory and what
                                    PoolKit keeps in it, never the host's own files, stay open after first unlock; before it, `.protectedData`; what PoolKit owns there,
                                    never the directory or the people file, is excluded from backups at every write), Maintenance (the
                                    background policy behind `registerBackgroundTasks()` and `setKeepsCurrent(_:)`: one task id,
                                    `<bundle id>.pool.maintenance`; a successor asked for first in every wake; local photos only;
                                    the charger above 500 left on the device; doubling delays after wakes that find nothing; a pass on app
                                    activation, inside wrap-up time so it stops before a suspension; its state in `background.json`, never written over while
                                    unread; before the first unlock `setKeepsCurrent` throws `.protectedData`), the power setting
                                    (`config.power`, checked before a pass and between its batches through `IndexOptions.pause`,
                                    the device read by `DeviceConditions`), the first-index helper (`indexContinuingInBackground(title:subtitle:)`, iOS 26:
                                    one system task per call under `<bundle id>.pool.index.*`, a plain pass when the system has
                                    no room, its system progress updated every 10 s while a pass works, stopped by PoolKit after
                                    2 minutes in which no pass lists, loads a photo, saves a batch or says something new).
                                    WorkIntents writes `unfinished-<kind>-<start>.json` beside the index for each index, text or
                                    face job and removes it on success. It reads the legacy `unfinished.json` for compatibility.
                                    A text or face job checks its whole request before it writes its entry (`ReadingRequest`); a job
                                    that does not cover the library leaves a library-wide entry of its kind owed. One entry per kind:
                                    between two narrow jobs the later request wins.
                                    Resumption retries at launch and after a call leaves work, again on `Backoff`'s waits while the
                                    app stays active (work that cannot run until something changes, such as faces without an installed
                                    model, an album the index lacks or a text or face job refused for a reason `isRetryable` calls not
                                    retryable, is never tried on `Backoff`: it waits for an activation or a call that leaves work, which
                                    wakes the loop; a pass that fails is tried again on the waits whatever the reason), after a power or heat pause once `deviceChanges` says the policy lets a
                                    pass run (app still active), and at the next activation otherwise, unless resumesUnfinishedWork
                                    is off. A wake reads text with `jobImage(…, network: false)`. Work entries and background.json
                                    are written through PoolSources' DurableFile. With `indexOptions.remoteWorkers` 0 no pass or text
                                    or face job fetches from iCloud, and a job ends instead of waiting for photos only there. PhotoIndexError wraps each component's
                                    error with a stable code, isRetryable and a suggestion. A host with its own composition (the pool CLI) keeps mapping the pieces'
                                    errors itself. AssetSources.source(id:photoLibrary:). The License Check: PoolConfig's
                                    publishableKey (nil: none), appID (a process without a bundle id) and licenseTransport;
                                    PhotoIndex makes one LicenseClient. Uses include indexing, listing, search, interpretation,
                                    profile and fit. prepare() does not count. licenseStatus reads the status.
Sources/PoolKit/PoolKit.docc        DocC articles generated from the PoolKit guides on docs.pool.day:
                                    never edit them here
Examples/PhotoSearch                The iOS 18+ sample shows Photos access, download and indexing progress, search results
                                    and Profile. Every file imports PoolKit without SPI. The Xcode project
                                    uses the local package at `../..` and has no signing team. CI builds the app for iOS.
                                    Its README gives the run instructions and CI build command.
Tests/<Module>Tests                 Swift Testing suites for the Sources/ module of that name, for each one that has tests
Package.swift                       Engine products SearchEngineKit and IndexingPipelineKit, one product per
                                    module under Sources/, and one test target per folder under Tests/
LICENSE.md                          The licence: Pool Source-Available License (pool.day/sdk/license)
THIRD_PARTY_NOTICES.md              Third-party licences; its marked blocks are generated, never edited by hand
Notices/notices.py                  Writes those blocks from a resolved package's pins: `python3 Notices/notices.py .`
.github/workflows/ci.yml            CI, on every pull request and push to `main`
.github/scripts/privacy-manifests.sh Fails when a target calls a required-reason API its PrivacyInfo.xcprivacy gives no
                                    listed reason for; CI runs it
README.md, .github/                 The front page of `ram-company/pool-kit`:
                                    header in dark and light, link preview, issue forms; SECURITY.md and
                                    CONTRIBUTING.md beside them. The README's table lists only products that
                                    exist; what comes next is one paragraph under it: keep both true
```

## Rules

- Modules under `Sources/` follow one rule. An interface module, named for the capability (`PoolSources`), holds protocols, value types and errors on Foundation and system frameworks only: no third-party dependency and no implementation. The one exception is a helper every implementation needs (`VideoSampler`, `FaceVector.normalized`, `FacePoints`, `DurableFile`), since implementations may not depend on each other. A seam only one family of implementations uses gets an interface module of its own (`PoolPhotoLibraryInternals`, which needs PhotoKit), so a host without that family never links it. An implementation module names what it is built on (`PoolFolderSource`) and depends on interface modules only. Fakes go in a testing module beside the interface (`PoolSourcesTesting`). Only a host (an app, the `pool` executable) picks implementations. The one exception is `PoolKit`, the package's composition root: it may depend on implementations, to give a host the defaults (`PoolConfig.standard(directory:)`), and nothing else here depends on it.
- `Sources/` targets use the CLI's strict settings (`strict` in `Package.swift`), build for iOS 18, macOS 15 and visionOS 2, and follow `pool`'s style: no formatter runs on them, so match the code around a change. `package` access stops at this package's edge, so what `pool` uses is `public`.
- Everything an app calls works from the package's lowest OS versions. Read a newer system interface behind `#available` with a fallback, and mark only a declaration that cannot exist below (the `Subprogress` overloads). A test with no availability mark is the proof: CI builds the tests at the lowest versions of all three platforms, and `PoolKitTests/FloorTests` holds the standard setup to it.
- One engine. The Pool app depends on this package's `SearchEngineKit` and `IndexingPipelineKit` products, static, with Sentencepiece as a binary target: no linker flags in a host. Keep app-only types out of `Engine/`.
- The engine imports no module of a host: no logging, analytics or dependency-injection library. Log through the module's `log`, which writes to `EngineLog`. A host installs a sink and its rule for counts in one call; a line that carries a count of the person's items writes it with `EngineLog.loggableCount`, and a line that is only counts checks `EngineLog.leavesCountsOut`.
- The engine builds for iOS 18, macOS 15 and visionOS 2. Images cross its boundary as `PlatformImage` (`UIImage` on iOS and visionOS, `CGImage` on macOS), and UIKit-only code stays behind `#if canImport(UIKit)`.
- A `Sources/` module's tests live beside it in `Tests/<Module>Tests`, on `strict`, and name exactly the modules they import; fakes come from the testing modules, and no test touches Photos, the network or pool's own data; the License Check's end-to-end test sends only to a stand-in server it starts on 127.0.0.1. `swift test` here runs them without downloading models. The engine's own tests live in the Pool app and run with the app's tests, against the release the app takes; code the SDK does not reach is the app's, so check the Pool app's sources before removing any of it.
- `Engine/` keeps the Pool app's formatting and lint rules.
- Every Core ML model in this package loads through `CoreMLModelConfiguration.load(computeUnits:)` (or `loadNotingCompile` where the compile is recorded), which makes the `MLModelConfiguration`: Core ML caches a compiled model by its configuration's options, so a second way of making one compiles the model twice. It holds the one undocumented interface in the modules PoolKit ships, the Neural Engine compile option on the M6 and A20 Pro, which may be faster (unmeasured), behind four guards (those chips by GPU name, Ultra left out; only `.all` and `.cpuAndNeuralEngine` loads; only when the configuration has the key as an `NSString` property; a load that fails with it is tried again without it, and it stays off for the process) and with the key's name split. Decide whether it applies once per load and pass that to `load` and to anything that records the compile. The engine keeps it off; `PoolConfig.fasterNeuralEngineCompile` turns it on unless the app turns it off, and a `false` from any config wins for the process. `CoreMLModelConfiguration` is `@_spi(PoolCLI)`. Everything else undocumented stays in `ram-company/pool-kit-spi`.
- CI runs `swift test --no-parallel` in debug and in release mode on macOS (one test at a time, because its runner has three cores), builds every library product and the tests for iOS and visionOS, builds the sample app, and runs the sample's tests on an iOS simulator (`sample-test`). The Pool app builds only the engine products, so only a change to `Engine/`, `Package.swift` or `Package.resolved` reaches it.
- Every host builds these modules from source, so every enum is exhaustive to a client: a `switch` without `@unknown default` breaks on a new case, and one with it only warns. `@frozen` therefore changes nothing in a build today; it marks the closed sets (an orientation, a hemisphere, a thermal state, a confidence, a choice between two or three fixed outcomes). An enum that will grow is not `@frozen`: `IndexStatus` and `IndexPause`, every error enum and the failure enums it carries (`SourceError.AccessFailure`, `IndexError.Name`, `QueryError.Conflict`), and `UnfinishedWork.Kind`. `pool`'s switches over these enums end in `@unknown default`; this package's own modules switch over each other's enums exhaustively, since they build as one package.
- `import PoolKit` shows an app's surface: what the guides, the README and the sample call. Plumbing that only `pool` replaces (scheduling seams, and the store, model and labeler seams behind them as they move) is `@_spi(PoolCLI) public`: outside the surface a plain `import` shows, with no compatibility promise. A public type that adopts an SPI protocol does so in an `@_spi(PoolCLI) extension`; a type that is all plumbing is SPI itself. PoolKit re-exports such a module with `@_exported @_spi(PoolCLI) public import`, and a module or test that uses its SPI imports it with `@_spi(PoolCLI)`. A symbol a guide or the sample names stays public: the docs site's check fails on a guide that names an SPI symbol, since its list of the API leaves SPI out.
- The docs site, docs.pool.day, describes `PhotoIndex`, `PoolConfig`, `PhotoQuery` and their results. Its list of error codes is read from the `details` switches in `PhotoIndexError.swift`, so keep each arm a `Details(…)` or an `error.details`, and its libraries table is the README's. A change to what `PhotoIndex` does or throws also updates the guide that describes it.
- A target that calls one of Apple's required-reason APIs (UserDefaults, file timestamps such as `attributesOfItem` or `contentModificationDateKey`, disk space, system boot time, active keyboards) carries a `PrivacyInfo.xcprivacy` resource that names the category and its reason: `SearchEmbeddingKit`, `SearchEngineKit`, `PoolDownloads`, `PoolFolderSource`, `PoolIndexSQLite`, `PoolLicensingURLSession` and `PoolThumbnailsFile` today. CI fails on a call without one.
- A change to `Package.resolved` also changes `THIRD_PARTY_NOTICES.md`: after `swift package resolve`, `python3 Notices/notices.py .` writes its marked blocks again from the resolved packages' licence files, and CI fails on a stale file.
