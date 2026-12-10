# Search and filters

Search with PhotoIndex by text, by a similar photo and by filters such as dates, regions, kinds and albums; read the results, page through them, read a typed search, compare embeddings and find photos that look alike.

## Text

```swift
let results = try await photos.search(text: "two people on a beach at sunset", limit: 30)
```

Write the text as a short caption of what the photo shows. This call works while indexing is still under way, and refuses blank text.

Once `readText` has read text in any photo, this call ranks by what the photos show and by the words in them together, so a search for "invoice" also finds the photo that word is written in. Until then it ranks by what the photos show alone. See [Text in photos](doc:Search#Text-in-photos).

## A query

`PhotoQuery` is plain data: set the fields you need and leave the rest.

```swift
var query = PhotoQuery()
query.texts = ["a dog on a beach", "a dog playing in the sand"]  // several wordings are averaged
query.from = Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 1))
query.to = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 1))
query.kinds = [.photo, .live]
query.favoritesOnly = true
query.limit = 30
query.allowPartial = true   // answer from what is indexed so far
let results = try await photos.search(query)
```

`from` is included and `to` is not, so `from` must be before `to`.

## What a query can say

| To find | Set |
|---|---|
| Photos that show something | `texts`. Several wordings are averaged, which is steadier than any one. For texts that name different things, set `textMatch = .any`: see [Several texts](doc:Search#Several-texts). |
| Photos like another photo | `similarTo`, the id of a photo in the index. |
| Not this | `excludedTexts`: leaves out photos closer to any of these than to `texts`. |
| No near-duplicates | `distinct`: folds bursts and retakes. |
| A time | `from`, `to`. |
| A region | `areas` (a circle or a polygon) or `boxes` (a `BoundingBox`). `hasLocation` asks only whether a photo has a location. See [Places](doc:PlacesGuide). |
| A kind | `kinds` (`.photo`, `.video`, `.live`, `.screenshot`, `.screenRecording`), `excludeScreenshots`, `traits` (Portrait, panorama, burst, slo-mo…), `orientation`, `minimumDuration` and `maximumDuration` (a video's length, as a `Duration`). |
| What Photos records | `favoritesOnly`, `editedOnly`, and from iOS 27, macOS 27 and visionOS 27 `minimumRating` and `caption` (text in the caption or keywords). |
| An album | `albums`, by title in any case or by id. |
| An auto album | `categories`: the label a pass gave the photo. |
| Text in the photo | `words`: the text read in the photo holds every one of these words. `hybrid` ranks by that text and the image together. Both see only photos `readText` has read: see [Text in photos](doc:Search#Text-in-photos). |
| An event | `events`: photos taken close together in time and place, by the `event` a result carries. |
| A place by name | `places`, once the place files are installed. See [Places](doc:PlacesGuide). |
| Only good matches | `minimumScore`. |
| An order and a page | `sort` (`.relevance`, `.newest`, `.oldest`), `limit` (1 to 10,000), `offset` (0 to 100,000). `sort = .newest` alone is a query: the latest photos. |

## Filters that need more than a pass

Some fields only see photos that an extra job has read:

- `words` and `hybrid` match text read in photos. `readText(in:)` reads it: see [Read the text in photos](doc:Indexing#Read-the-text-in-photos). `hybrid` needs `texts` and the order `.relevance`.
- `creators` matches the app that made a photo. `PhotoIndex` does not run that job today.
- `people`, and `alone`, which needs it: the people `readFaces()` found and the app named, with `config.faces` set. Every one of them must be in a photo, or one of them at least with `peopleMatch = .any`. See [People](doc:People).

`SearchResults.filterCoverage` reports how far such a job has got. For each of these filters in the query, it holds how many photos the job has read (`covered`) of those it applies to (`of`). It is empty once the job has read them all.

```swift
try await photos.readText()

var query = PhotoQuery()
query.words = ["boarding", "pass"]
let results = try await photos.search(query)
if let text = results.filterCoverage.first(where: { $0.filter == .words }) {
    print("Text is read in \(text.covered) of \(text.of) photos")
}
```

## Several texts

Several `texts` are one target by default: their average direction, steadier when they are wordings of one thing. When they name different things, such as the pieces of an outfit, set `textMatch = .any`: each text then counts on its own, a photo scores its closest text, and `minimumScore` asks that one of them comes that close. Either way, `Match.textScores` has the photo's score for each text, in the order of `texts`, so you can tell which one found it:

```swift
var query = PhotoQuery()
query.texts = ["a denim jacket", "white sneakers", "a black dress"]
query.textMatch = .any
query.minimumScore = 0.09
for match in try await photos.search(query).matches {
    let closest = match.textScores.indices.max { match.textScores[$0] < match.textScores[$1] }
    print(match.photo.id, closest.map { query.texts[$0] } ?? "")
}
```

For a video, each text's score is its closest frame's. With `hybrid`, the words of all the texts still rank as one list. `excludedTexts` are compared with the score the photo got.

## Text in photos

`readText(in:)` reads the text in photos: see [Read the text in photos](doc:Indexing#Read-the-text-in-photos). Three things use it:

```swift
try await photos.readText()

// A plain search ranks by meaning and by the words in the photos together.
let results = try await photos.search(text: "invoice 204")

// A query ranks by meaning alone unless it sets `hybrid`.
var query = PhotoQuery()
query.texts = ["invoice 204"]
let byMeaning = try await photos.search(query)

// The text read from one photo.
if let match = results.matches.first, let text = try await photos.text(of: match.photo) {
    print(text)
}
```

- `search(text:limit:)` ranks by words too from the moment any photo has read text. The ranking is the one `hybrid` asks for: the best photos by image and the best by their words are merged by rank, and only photos with words are reordered, among themselves: a photo without words keeps its place among the best by image.
- A `Match` that words helped order carries `fusion`, the value that ordered it. Its `score` stays the image's similarity, so scores are then not in order. Compare scores only from a `PhotoQuery` without `hybrid`.
- `text(of:)` returns nil while the photo's text is unread or the index does not hold the photo, and an empty string when the photo shows no text.

## Results

`search` returns `SearchResults`:

- `matches`: each `Match` has the `photo` (a `PhotoRecord`: id, dates, location, kind, size, traits, caption, keywords, place, event), a `score`, `textScores` (its score for each of the query's `texts`), the `area` it fell in when the query had areas, for a video the `moment`, how far into the clip the frame that matched best is (a `Duration`), `fusion` when words helped order it, and `reasons`: see [Why a photo matched](doc:Search#Why-a-photo-matched).
- `totalCount`: photos that pass the filters, before `distinct` folds any.
- `hasMore`: whether a later page holds anything.
- `partial` and `coverage`: whether the index was still filling, and how far it had got.
- `resolvedFilters`: what each place, album or category name was taken for, whether or not any photo matched.

A score is the cosine similarity between the photo and the text or photo searched for; it is nil for a search without text or a similar photo. Scores rank photos and are not probabilities: a text search ranks every photo that passes the filters, so the last results of a long page may not show the text at all.

## Why a photo matched

Each `Match` carries `reasons`, an array of `Match.Reason`: the facts the index holds that put the photo among the results. No model writes them, and none is a guess. Your app words them, as a caption or as chips under a result.

```swift
for match in results.matches {
    for reason in match.reasons {
        switch reason {
        case .words(let words): print("says", words.joined(separator: ", "))
        case .place(let place): print("taken in", place)
        case .dates(let from, let to): print("taken between", from ?? .distantPast, "and", to ?? .distantFuture)
        case .category(let album): print("in", album)
        @unknown default: break
        }
    }
}
```

| Reason | When a match has it | What it holds |
|---|---|---|
| `.words` | The query set `words`, or the text read from the photo holds words of the search text. A query with `texts` gives the same words with or without `hybrid`. | The words of `words`, then the words of the search text found in the text read from the photo, in the order asked. A word most photos hold, such as "the", is left out, as the ranking leaves it out. |
| `.place` | The query asked for a place. | The photo's place as the index names it, such as "Lisbon, Portugal". For a place nothing is filed under, such as a district, it is the name asked for, since the photo matched by lying inside that place's outline. |
| `.dates` | The query set `from` or `to`. | The dates asked for: `from` is included and `to` is not. |
| `.category` | The query set `categories`. | The photo's auto album. |

They come in that order. A plain search for "invoice 204", once text was read, gives the photo of the invoice `[.words(["invoice", "204"])]` and a photo that only looks like one `[]`. A query for the same text with a place, a month and an auto album gives:

```swift
[.words(["invoice", "204"]), .place("Lisbon, Portugal"), .dates(from: march, to: april), .category("Receipt")]
```

A photo found only by what it shows has no reasons: its `score` is all the index holds about why.

## Embeddings

An embedding is the vector the search model gives an image or a text: what the index stores for each photo and what a search compares it with. Compare a crop, a camera frame or a picture from elsewhere with your photos, or with a few labels, without a search:

```swift
let piece = try await photos.embedding(of: crop)                  // a CGImage
let pieces = try await photos.embeddings(of: crops)               // several, in the model's batches
let stored = try await photos.embedding(of: match.photo)          // the photo's, as the index holds it
let alike = piece.similarity(to: try await photos.embedding(of: "a denim jacket"))

// Which of a few labels fits a picture best.
let scores = try await photos.similarities(of: crop, to: ["a shirt", "jeans", "sneakers"])
```

- `Embedding.similarity(to:)` is the cosine similarity `Match.score` and `minimumScore` use. It is nil between embeddings of different models, since only embeddings of one model compare. `similarities(of:to:)` gives the same numbers: compare them with each other, or with a bar measured for the model. They are not probabilities.
- An image's or a text's embedding needs the model installed (`prepare()`). The image encoder loads on the first call, is shared by calls that overlap and is let go a minute after the last one. It is not a pass's encoder, so it runs while a pass does. For several images, `embeddings(of:)` is much faster than one call per image.
- A photo's embedding is read from the index without running the model. It is nil while the photo is not embedded, when the index does not hold it, and when the person no longer shares it.
- An image the model cannot read throws `picture.unreadable`.

## Photos that look alike

`similarGroups` finds photos taken close together that look nearly the same: retakes, bursts and copies, for an app that helps clean a library up.

```swift
for group in try await photos.similarGroups() {
    let keep = try await photos.bestShot(in: group)
    let others = group.photos.filter { $0.id != keep.id }
    let sizes = try await photos.byteSizes(of: others)
    // Before OS 27 Photos says no sizes: show nothing rather than zero.
    let saved = sizes.count == others.count ? "\(sizes.values.reduce(0, +)) bytes" : "an unknown amount"
    print("\(group.photos.count) alike, keep \(keep.id), \(saved) to save")
}
```

- A photo joins a group when it is at least `minimumSimilarity` alike to one of the group's photos, on the scale of `Match.score`, and was taken within `window` of the group's first photo, so a slow drift never chains into one long group. The defaults are 0.95 and 90 seconds.
- Each group lists its photos oldest first; groups come in the order they start, and a single photo is never a group.
- `bestShot(in:)` suggests the photo to keep: the one Vision rates the best picture, among the group's favourites when it has any, the newer on a tie. It loads each photo's picture to rate it, passes over one that cannot load or is no longer shared, and throws `picture.missing` when none is left. Which one to keep stays your app's choice; each record also carries `isFavorite`, its size and its dates.
- `byteSizes(of:)` says how many bytes each photo takes in the library, for showing what a clean-up saves. Photos counts all of a photo's files, a Live Photo's video and an edit's too, from iOS, macOS and visionOS 27, and says nothing earlier. A folder gives each file's size. A photo the source cannot size, or the person no longer shares, is left out.
- A `PhotoQuery` chooses the photos: every one by default, and without `kinds` neither videos nor screen recordings. Its texts, similar photo, score floor, order and paging are not read. Photos without a date or an embedding are left out.
- No model runs: the index's embeddings are read once, oldest first.

## Paging

Raise `offset` by `limit` while `hasMore` is true:

```swift
var query = PhotoQuery()
query.texts = ["a receipt"]
query.limit = 50
var page = try await photos.search(query)
while page.hasMore {
    query.offset += query.limit
    page = try await photos.search(query)
}
```

With `distinct`, `totalCount` cannot give the number of pages, since it counts photos before any fold. `hasMore` still says whether a next page holds anything.

## Read a typed search

`search` matches its text as a whole against what photos show: it does not read "last spring" or "in Tokyo" out of it. `interpret` does that reading and applies nothing. It returns candidates, each tied to the words it was read from, for your app to offer as chips:

```swift
let reading = try await photos.interpret("receipts from last spring in Tokyo")
var chosen = reading.certain                 // the candidates sure enough to offer as already chosen
for candidate in reading.candidates {
    // candidate.payload: .dates, .place, .kind, .category, .favorites, …
    // candidate.range: the characters of reading.text it was read from
}
let results = try await photos.search(reading.query(accepting: chosen))
```

- `query(accepting:)` builds the `PhotoQuery`: the accepted candidates become filters, and the rest of the text stays the search text. With nothing accepted it searches the text as typed.
- Only English dates, places and media kinds come back `certain`, and only when the index has read what they filter by. Everything else is `suggested`, with a `reason`.
- A place or an auto album is offered only when the index has photos of it. With `PoolConfig.faces` set, the named people `people()` lists are read out of the text too, as suggestions; a name two people share names neither. Without it no person is offered.
- Relative dates such as "last month" are read once, against the `InterpretationContext` you pass (now, the calendar and the hemisphere for seasons; the default is the device's), so a query keeps them across pages.
- German and Russian are read too.

## Only the photos the person shares

Search shows only photos the person lets the app read now. Before a search runs, photos that left their selection are removed from the index with everything read from them, so none can rank, count or be the `similarTo` photo. `embedding(of:)` for a photo, `text(of:)` and `similarGroups` follow the same rule. While the library cannot say what the person shares (access denied, restricted, not asked, or the library unavailable), `search` throws a `source` error, such as `source.access_denied`, and keeps the index for when it can. If photos left the selection while a pass holds the index, `search` throws `index.indexer_running`, which is retryable. [Selected photos](doc:LimitedAccess) has the rest.

## When a search is refused

A query that cannot mean anything is refused as `search.invalid_query`, with a `QueryError` that says why: no text and no filters (`.empty`), `limit` or `offset` out of range, `from` not before `to`, or filters that cancel each other (`.conflict`). A name the index does not hold, such as an album title, throws `index.unknown_name` with the names close to it, so an empty result always means "nothing matched". [Errors](doc:Errors) has the rest.
