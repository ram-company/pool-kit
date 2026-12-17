public import Foundation
public import PoolCategories
public import PoolDownloads
public import PoolFaces
public import PoolIndex
public import PoolModels
public import PoolPeople
public import PoolPlaces
public import PoolScheduling
public import PoolSearch
public import PoolSources

/// Everything `PhotoIndex` throws, with the error of the piece that failed kept whole. Each error
/// has a stable `code`, says whether trying again can work, and suggests what to do.
/// Cases may be added in a minor version, so branch on `code` or end a `switch` with `default`.
public enum PhotoIndexError: Error, LocalizedError {
    /// The search model: installing, loading or running it.
    case model(ModelError)
    /// The index file, outside a pass: opening it, or a second pass while one runs.
    case index(IndexError)
    /// A pass stopped: the index, a photo source or a category labeler failed, or it was cancelled
    /// (always `.indexing(.cancelled)`, whatever was under way when it stopped).
    case indexing(IndexingError<Never>)
    /// A search was refused: the query, an index that has not got far enough, or a photo it does not hold.
    case search(SearchError<Never>)
    case download(DownloadError)
    /// The photo categories head, or a category labeler outside a pass.
    case category(CategoryError)
    case places(PlacesError)
    /// The photo library cannot say now which photos the person shares, or refused access: the same
    /// case from `index()` and `search`.
    case source(SourceError)
    /// What `PhotoIndex` does not do yet, or what the config lacks for it (such as `faces`), as a sentence.
    case notSupported(String)
    /// `watch` with `.strict`, `.standard` or `.loose` on a search model that has no measured bar for them.
    case unmeasuredBar(model: String)
    /// The device has not been unlocked since it started, so the index's files cannot be opened yet.
    /// Nothing changed: index again after the person unlocks it.
    case protectedData
    /// Background work: registering the maintenance task or asking the system for a wake.
    case scheduling(SchedulingError)
    /// Loading a photo's picture: one its source no longer has or the person no longer shares (`picture.missing`),
    /// one only in a remote store, or a load that failed, ran out of time or was cancelled.
    case picture(ImageFailure)
    /// A picture asked for at a size with no pixels: zero, negative or not finite, either way (`picture.invalid_size`).
    case invalidPictureSize
    /// The model's files are not in the config's directory, and the config has no `installMissing` to
    /// fetch them. Its code is `model.not_installed`, as for a config that installs.
    case installsNothing(model: String)
    /// People: the record of what the person said, or an edit to people or faces that changed since the app read them.
    case people(PeopleError)
    /// The face setup's model could not load or read a photo, or its grouper failed.
    case faces(FaceModelError)

    /// A stable identifier, `<piece>.<reason>`, to branch on or log.
    public var code: String { details.code }
    /// Whether the same call can work later without changing anything: a network failure, a
    /// cancellation, an index that is still filling.
    public var isRetryable: Bool { details.retry }
    /// Whether it was cancelled, by whichever piece: every code that ends in `.cancelled`.
    public var isCancellation: Bool { code.hasSuffix(".cancelled") }
    /// What to do, in a short sentence for a developer.
    public var suggestion: String { details.suggestion }
    /// The suggestion, for code that reads `LocalizedError`.
    public var recoverySuggestion: String? { suggestion }
    /// The suggestion and the code, never what the error carries: names, ids and paths stay out of logs.
    public var errorDescription: String? { "\(suggestion) (\(code))" }

    private var details: Details {
        switch self {
        case .model(let error): error.details.prefixed("model")
        case .index(let error): error.details.prefixed("index")
        case .indexing(let error): error.details.prefixed("indexing")
        case .search(let error): error.details.prefixed("search")
        case .download(let error): error.details.prefixed("download")
        case .category(let error): error.details.prefixed("category")
        case .places(let error): error.details.prefixed("places")
        case .source(let error): error.details.prefixed("source")
        case .notSupported: Details("not_supported", false, "Leave this part out of the call, or set up what the message names; PhotoIndex does not do it with this config.")
        case .unmeasuredBar: Details("watch.unmeasured_bar", false, "This search model has no measured bar for .strict, .standard or .loose: watch with .minimumScore(_:).")
        case .protectedData: Details("protected_data", true, "Call again once the person has unlocked the device.")
        case .scheduling(let error): error.details.prefixed("scheduling")
        case .picture(let error): error.details.prefixed("picture")
        case .invalidPictureSize: Details("picture.invalid_size", false, "Ask for a size of at least one pixel each way, in pixels: a view's size times the screen's scale.")
        case .installsNothing:
            Details("model.not_installed", false, "This config installs nothing: put the model's files in its directory, or pass installMissing.")
        case .people(let error): error.details.prefixed("people")
        case .faces(let error): error.details.prefixed("faces")
        }
    }

    /// What a config made with `searchesText: false` answers to whatever would embed a text.
    static let searchesNoText = PhotoIndexError.notSupported(
        "This config searches no text: make it with searchesText on, the default of PoolConfig.standard, then call prepare().")

    /// A model's error; missing files are `.installsNothing` for a config without an installer.
    static func lifted(_ error: ModelError, installs: Bool) -> PhotoIndexError {
        if !installs, case .notInstalled(let model) = error { return .installsNothing(model: model) }
        return .model(error)
    }

    /// A pass's error, with what a collaborator threw lifted out, a stop as `.indexing(.cancelled)`, and
    /// refused access as `.source`, as search throws it.
    init(_ error: IndexingError<PhotoIndexError>) {
        self = switch error {
        case .failed(.index(.cancelled)), .index(.cancelled): .indexing(.cancelled)
        case .failed(let error): error
        case .index(.unknownName(let kind, let name, let known)): .index(.unknownName(kind, name, known: known))
        case .index(let error): .indexing(.index(error))
        case .source(.access(let reason)): .source(.access(reason))
        case .source(let error): .indexing(.source(error))
        case .photoLabeler(let error): .indexing(.photoLabeler(error))
        case .screenshotLabeler(let error): .indexing(.screenshotLabeler(error))
        case .cancelled: .indexing(.cancelled)
        }
    }

    /// A search's error, with what the index, the people lookup or the model threw lifted out.
    init(_ error: SearchError<PhotoIndexError>) {
        self = switch error {
        case .failed(let error): error
        case .invalidQuery(let error): .search(.invalidQuery(error))
        case .notIndexed(let model): .search(.notIndexed(model: model))
        case .indexing(let progress): .search(.indexing(progress))
        case .notFound(let id): .search(.notFound(id))
        }
    }
}

private struct Details {
    var code: String
    var retry: Bool
    var suggestion: String

    init(_ code: String, _ retry: Bool, _ suggestion: String) {
        self.code = code
        self.retry = retry
        self.suggestion = suggestion
    }

    func prefixed(_ piece: String) -> Details {
        Details("\(piece).\(code)", retry, suggestion)
    }
}

private let retryCancelled = "It was cancelled; call it again to carry on."

extension ModelError {
    fileprivate var details: Details {
        switch self {
        case .unknown: Details("unknown", false, "Use a model from SearchModel.catalog.")
        case .notInstalled: Details("not_installed", false, "Call prepare() before indexing or searching.")
        case .downloadFailed: Details("download_failed", true, "Check the network and call prepare() again.")
        case .checksumMismatch:
            Details("checksum_mismatch", true, "Call prepare() again to fetch the damaged file anew; with no installMissing, put an intact copy in the model directory.")
        case .unwritable: Details("unwritable", false, "Give the config a directory and a model directory the app can write to, with free space.")
        case .loadFailed:
            Details("load_failed", false, "Delete the model's folder in the config's model directory, then call prepare(); with no installMissing, put the files back yourself.")
        case .conversionFailed: Details("conversion_failed", false, "Check the model folder you brought.")
        case .invalidArgument: Details("invalid_argument", false, "Pick a model and backend the config can run.")
        case .cancelled: Details("cancelled", true, retryCancelled)
        }
    }
}

extension IndexError {
    fileprivate var details: Details {
        switch self {
        case .storage: Details("storage", false, "Check free space and that the config's directory is writable.")
        case .newerIndex: Details("newer_index", false, "A newer build made this index; update the app or give it another directory.")
        case .indexerRunning: Details("indexer_running", true, "Wait for the running pass to end, then call again.")
        case .io: Details("io", false, "Check that the config's directory is writable.")
        case .cancelled: Details("cancelled", true, retryCancelled)
        case .unknownName: Details("unknown_name", false, "Use one of the names the error lists as known.")
        case .ambiguousAlbum: Details("ambiguous_album", false, "Name the album by one of the ids the error lists.")
        }
    }
}

extension IndexingError where Failure == Never {
    fileprivate var details: Details {
        switch self {
        case .index(let error): error.details
        case .source(let error): error.details.prefixed("source")
        case .photoLabeler(let error): error.details.prefixed("photo_labeler")
        case .screenshotLabeler(let error): error.details.prefixed("screenshot_labeler")
        case .cancelled: Details("cancelled", true, "The pass stopped and lost nothing saved; index() again resumes from the last saved batch.")
        }
    }
}

extension SearchError where Failure == Never {
    fileprivate var details: Details {
        switch self {
        case .invalidQuery(let error): error.details
        case .notIndexed: Details("not_indexed", true, "Call index() first; search once photos have vectors.")
        case .indexing: Details("indexing", true, "Wait for index() to finish, or set allowPartial on the query.")
        case .notFound: Details("not_found", false, "Search like a photo the index holds.")
        }
    }
}

extension QueryError {
    fileprivate var details: Details {
        switch self {
        case .empty: Details("invalid_query", false, "Give the search text, a photo to search like, or a filter; blank text searches nothing.")
        case .limitOutOfRange: Details("invalid_query", false, "Set the query's limit from 1 to 10,000, and a job's newest to 1 or more.")
        case .offsetOutOfRange: Details("invalid_query", false, "Set the query's offset from 0 to 100,000.")
        case .conflict: Details("invalid_query", false, "Drop one of the filters that rule each other out.")
        case .fromNotBeforeTo: Details("invalid_query", false, "Set the query's from before its to, which is exclusive.")
        case .blankWord: Details("invalid_query", false, "Leave blank words out of the query's words.")
        case .hybridWithoutRankedText: Details("invalid_query", false, "Rank by words only with search text and relevance order.")
        case .invalidRegion: Details("invalid_query", false, "Fix the query's point, box or radius.")
        case .invalidAreas: Details("invalid_query", false, "Fix the query's areas.")
        }
    }
}

extension SourceError {
    fileprivate var details: Details {
        switch self {
        case .access(.notDetermined): Details("access_not_determined", false, "Ask the person for access to their photos, then call again.")
        case .access(.denied): Details("access_denied", false, "The person refused access to their photos; they can allow it in Settings.")
        case .access(.restricted): Details("access_restricted", false, "Access to photos is restricted on this device.")
        case .access(.limited): Details("access_limited", false, "This source needs full access to the photo library; the Photos source reads selected photos too.")
        case .unreadable: Details("unreadable", false, "Check that the photos are there and readable.")
        case .notAnswering: Details("not_answering", true, "Ask the person to answer the system's question about the folder, then index again.")
        case .unknownSource: Details("unknown_source", false, "Index a source the config holds.")
        }
    }
}

extension ImageFailure {
    fileprivate var details: Details {
        switch self {
        case .missing: Details("missing", false, "Show the photo no more: its source no longer has it, or the person no longer shares it.")
        case .notOnDevice: Details("not_on_device", true, "Load it again on a network, or show a placeholder.")
        case .timedOut: Details("timed_out", true, "Try again; the source did not answer in time.")
        case .cancelled: Details("cancelled", true, retryCancelled)
        case .unreadable: Details("unreadable", false, "Check that the photo is there and readable.")
        case .notAnswering: Details("not_answering", true, "Ask the person to answer the system's question about the folder, then try again.")
        }
    }
}

extension DownloadError {
    fileprivate var details: Details {
        switch self {
        case .failed: Details("failed", true, "Check the network and try again.")
        case .cancelled: Details("cancelled", true, retryCancelled)
        }
    }
}

extension CategoryError {
    fileprivate var details: Details {
        switch self {
        case .unreadable: Details("unreadable", false, "Call prepare() to fetch the category files again; with no installMissing, put intact ones in the model directory.")
        case .downloadFailed: Details("download_failed", true, "Check the network and call prepare() again.")
        case .cancelled: Details("cancelled", true, retryCancelled)
        }
    }
}

extension PlacesError {
    fileprivate var details: Details {
        switch self {
        case .downloadFailed: Details("download_failed", true, "Check the network and try again.")
        case .unverifiedArchive: Details("unverified_archive", false, "Give the archive's SHA-256 with its address.")
        case .failed: Details("failed", false, "Install the place files again.")
        case .cancelled: Details("cancelled", true, retryCancelled)
        }
    }
}

extension SchedulingError {
    fileprivate var details: Details {
        switch self {
        case .missingInfoPlistEntry(let key, let value):
            Details("missing_info_plist_entry", false, "Add \(value) to \(key) in the app's Info.plist.")
        case .registrationRefused: Details("registration_refused", false, "Call registerBackgroundTasks() once, before the app finishes launching.")
        case .unavailable: Details("unavailable", true, "Background work is off for the app (Background App Refresh) or not available here; index in the foreground.")
        case .notPermitted:
            Details("not_permitted", false, "Call registerBackgroundTasks() before the app finishes launching; it checks the task id's Info.plist entries.")
        case .tooManyPending: Details("too_many_pending", true, "Cancel some of the app's own pending background requests.")
        case .rejected: Details("rejected", true, "Try again later.")
        }
    }
}

extension PeopleError {
    fileprivate var details: Details {
        switch self {
        case .nameTaken: Details("name_taken", false, "Someone already goes by that name: merge into them to say these faces are them too, or pick another name.")
        case .nameInUse: Details("name_in_use", false, "Someone else goes by that name: pick another, or merge the two people.")
        case .changed: Details("changed", true, "What the edit was about changed since it was read: read people() again, then call again.")
        case .nothingToUndo: Details("nothing_to_undo", false, "There is nothing left to take back.")
        case .unknownPerson: Details("unknown_person", false, "Name someone people() lists.")
        case .invalid: Details("invalid", false, "Leave this edit out: the record of people cannot take it.")
        case .storeUnreadable: Details("store_unreadable", false, "Move the people file aside to start empty; nothing in the index is lost.")
        case .unwritable: Details("unwritable", false, "Give the config a directory the app can write to, with free space.")
        case .locked: Details("locked", true, "Another process is saving people and has not finished: call again in a moment.")
        }
    }
}

extension FaceModelError {
    fileprivate var details: Details {
        switch self {
        case .unreadable: Details("unreadable", false, "Install the face model again, or point the face setup at the folder that holds it.")
        case .readFailed: Details("read_failed", true, "Call readFaces() again: the photo stays unread until then.")
        }
    }
}
