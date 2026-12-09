# Watch for new photos

Register a watch at launch and hear about new photos that match its text, from a pass in the app or a background wake; read the inbox of matches and mark them read.

A watch tells your app when a new photo shows something: a boarding pass, a receipt, the person's dog. Register it at every launch with the same id, as you register background tasks:

```swift
try photos.watch("boarding-pass", for: "a boarding pass") { newMatches in
    await remind(about: newMatches)
}
try photos.watch("my-dog", for: "my dog", sensitivity: .loose)
```

Every pass checks the photos it embedded against every watch the index keeps, background wakes included, so a watch works best when the index is [kept current in the background](doc:Indexing#In-the-background) with `setKeepsCurrent(true)`. Registering needs nothing installed, so call `watch` before or after `prepare()`, as long as it comes before the first pass of the launch. A pass the [power setting](doc:Indexing#Power) paused leaves its new photos for the next pass to check.

## What counts as a match

A match is a photo added to the library after the watch was first registered, whose image comes as close to the watch's text as its sensitivity asks:

| Sensitivity | What it means |
|---|---|
| `.strict` | Fewer matches than `.standard`. |
| `.standard` | PoolKit's bar for the search model in use. The default. |
| `.loose` | More matches, more of them wrong. |
| `.minimumScore(_:)` | Your own bar: the similarity a photo must reach, on the model's scale. |

Photos already in the library never match, so the first index of a library sends nothing. When the library does not record when a photo was added, as before iOS 26 and in folders, PoolKit counts a photo as added when a pass after the first index of its library first finds it, or when it was taken if that is later. Each photo is matched against a watch once: a photo edited later is not sent again while its match is in the inbox.

> Note:
> For SigLIP 2, the bars behind `.strict`, `.standard` and `.loose` were measured on COCO val2017, 5,000 public photos labelled with 80 kinds of object: about 9 in 10, 8 in 10 and 5 in 10 of their matches were right, and they found about a quarter, three in eight and three in five of the photos that showed what the text names. A rarer subject has fewer right matches at the same bar, since fewer photos show it. Choose `.strict`, or a higher bar of your own, when a wrong match costs more than a missed one, and `.loose` when a missed one costs more. On a search model without a bar, `watch` throws `watch.unmeasured_bar`, whose case carries the model's id, and registers nothing; `.minimumScore(_:)` works with any model.

## The inbox

Every match goes to its watch's inbox, whether or not a handler is registered. The inbox keeps the newest 500 matches.

```swift
let unread = try await photos.unreadMatches(for: "boarding-pass")
show(unread)
try await photos.markRead(unread)
```

- `markRead(_:)` works while a pass, `readText` or `readFaces` holds the index too: the matches count as read in your app at once, and that call saves the mark as it ends, not `markRead`; when it fails, the next one saves it. When your app ends before that, those matches come back unread.
- `unreadMatches(for:)` returns the matches not marked read, newest first. Each `WatchMatch` has a unique `id`, the `photo`, its `score` and when it was found (`foundAt`).
- A photo the person no longer shares leaves the inbox with the index. While the library cannot say what the person shares, `unreadMatches(for:)` throws that source error, as a search does.

## The handler

A handler registered in this process is called once a pass has let go of the index, with the matches that are unread and still shared, and they are marked read when it returns. Several calls waiting on one pass deliver each match once. The pass's call returns after the handlers do, so in a background wake keep the handler short: store the matches or schedule a notification, and leave downloads for when the app is open.

A handler may see a match twice. When the app ends after the handler acted but before the read mark was saved, the next pass gives that match again. Use `WatchMatch.id` to tell.

## Change or remove a watch

Registering an id again with other text or another sensitivity changes the watch; it keeps its start and its inbox. To stop watching:

```swift
try await photos.removeWatch("boarding-pass")
```

The watch and its inbox go. While a pass, `readText` or `readFaces` holds the index, in your app or in an extension, `removeWatch` throws `indexer_running`, which is retryable, and the watch goes on as it was: try again once the pass ends.
