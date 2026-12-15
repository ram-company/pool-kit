# People

Read faces with a face model you choose, group them into people, name them, show their faces, and search by person.

`PhotoIndex` reads faces, groups them into people, lets the person name and correct them, and searches by person. PoolKit ships no face model: you choose one and set it on the config. Reading and grouping faces is local, and PoolKit sends nothing about faces anywhere.

## Choose a face model

`PoolConfig.faces` is a `FaceSetup`: the model that reads faces and the way faces are grouped. It is nil in the standard setup, so nothing about faces runs until you set it.

```swift
var config = PoolConfig.standard(directory: directory)
config.faces = .openModel("sface", in: directory)   // an open model installed in the directory
let photos = PhotoIndex(config: config)
```

A face model sits behind two protocols in `PoolFaces`, so a model from any lab fits:

- `FaceReading` takes a whole photo and returns its faces, each with a vector. A model brings its own way of finding faces.
- `FaceGrouper` takes one model's vectors and what the person said, and returns groups of faces. It may throw `FaceModelError`, as a grouper in another process can; the stored groups then stay as they were.

`FaceSetup.vision(source:makeEmbedder:)` pairs Apple Vision, which finds the faces, with any `FaceEmbedder`, and groups with PoolKit's own grouping. An adapter package can give a whole setup of its own, its own grouping included.

## Read faces

```swift
let summary = try await photos.readFaces()
// summary.read, summary.faces, summary.unreadable, summary.groups
```

An app that only needs people sets `config.faces` and calls `readFaces()`: no `prepare()` and no `index()`, so the search model is never downloaded or loaded. People and search by person work without it.

- It reads the library's stills, newest first, each once for each model. It lists the library first, as `index()` does but without embedding, so `readFaces(progress:)` has no count until the list is done. Screenshots are left out unless the query's `kinds` ask for them. `readFaces(in:)` takes a `PhotoQuery` whose filters narrow which photos are read; its `limit` does not.
- `readFaces(in:newest:)` reads only the newest `newest` stills the query leaves in, by date, read or not. A later call with a larger number reads only what is new among them, and a smaller one reads nothing. Inside them the order is the same as without it, and text read alongside comes from those photos alone. Grouping still covers every face read. A number below 1 throws `search.invalid_query`.
- `status` reports the listing's steps first (`.readingLibrary`, `.listingLibrary`, `.savingLibrary`), then `.readingFaces(read:faces:)` while photos are unread, then `.ready`.
- `photos.faces` follows the run on its own: `.listingLibrary`, then `.reading(read:of:faces:)`, the photos read of those unread when it began and the faces found, then `.grouping`, then `.done(summary)`. A run the power setting holds reads `.paused(reason, read:of:)`. A run that fails or is stopped reads `.failed(error)` with the error the call threw; a stop reads `indexing.cancelled`. It is the directory's, so a run from any `PhotoIndex` of it shows, and `photos.setup` reads it beside the other stages (see [Every stage at once](doc:Indexing#Every-stage-at-once)). A later PoolKit can add a case, so a `switch` over it ends in `default`.
- It reads its unread stills a run of the newest 1,000 at a time, newest run first. Inside a run it reads the photos on the device first and then the photos only in iCloud, those most likely to show a person first: PoolKit scores them once from the search vectors the index holds, an index without them, as for an app that only reads faces, keeps the newest-first order, and photos not embedded yet come last. So last month's photos in iCloud are read before a photo from years ago that happens to be on the device. The order changes, not what is read: with `newest:` the same photos are read, the runs only split them. A call that may not download reads in one run, newest first. For a photo only in iCloud it asks Photos for a copy at the size it reads, and downloads the photo's own file only when that copy comes back too small or Photos cannot draw one. A copy that fails on the network or runs out of time leaves the photo for the next call. Once your app reads text (`readText(in:)` has read some, or a call of it is unfinished), the photo's unread text is read from the same picture, so a photo only in iCloud is downloaded once for both; a pass that reads faces does the same.
- The power setting holds it as it holds a pass your app starts: by default only when the device is seriously hot, since Low Power Mode leaves your app's own calls running (see [Power](doc:Indexing#Power)). A held call returns with `paused` set, the faces read so far stay, grouping waits for the run that reads the rest, and PoolKit goes on with it while the app is active once the power setting lets its own work run: by default, once the device has cooled and Low Power Mode is off.
- Cancel the task to stop. The faces saved so far stay, and the next call reads the rest.
- Grouping comes last. A call stopped before it leaves the grouping owed, and the next call groups even when no photo is left to read.
- A photo that cannot be loaded or read now counts as `unreadable` and waits for the next call.
- A background wake never reads faces. Call `readFaces()` or `index()` while the app is open.

An app that searches and finds people calls `index()` alone. With `config.faces` set, a pass reads faces once its photos are embedded: in the same run, it reads the faces of every still but screenshots, newest first, and groups them into people, and `faces` follows it from `.reading(read:of:faces:)`: a pass sets no `.listingLibrary`.

- The power setting pauses the faces as it pauses the embedding. The pass returns with `paused` set, the faces read so far stay, and grouping waits for the run that reads the rest.
- While the face model is not installed (`FaceSetup.isInstalled` returns false) or cannot load, the pass leaves the faces out and ends well. They stay owed in `unfinished`, and a later pass reads them. A model that cannot load sets `faces` to `.failed` with the reason. Any other face failure fails the call, with every photo it embedded saved.
- A setup of your own says whether its model is there through `isInstalled`, asked without loading it. Without one, PoolKit takes the model as installed, so a missing model fails each pass's face reading and the faces wait for the next.

## List, name and correct people

```swift
let people = try await photos.people()           // named people first, then groups nobody named
try await photos.name(people[0], as: "Maya")
let faces = try await photos.faces(of: people[0])
let avatar = try await photos.image(of: faces[0], fitting: CGSize(width: 180, height: 180))
try await photos.reject(faces[3], from: people[0])   // "this is not Maya"
try await photos.merge(people[4], into: people[0])   // "these are one person"
```

- `image(of:fitting:)` gives a face's picture for people to look at: a square around the face with a margin, upright and kept inside the photo (a face at the edge is then off centre), as large as fits the size without enlarging the photo. The photo loads once for it and is not stored: a small face in a large photo comes from a picture at most 2,048 pixels long, or four times the side asked for when that is larger. It throws `picture.missing` for a photo the person no longer shares.
- `people()` lists the people named, most photos first, then the groups nobody named yet that are in two photos or more. A group's id, such as `g12`, holds only until faces are grouped again.
- `reject(_:from:)` works for someone named and for a group nobody named. From a group nobody named, the face leaves before the call returns and stays out when faces are grouped again, so a wrong face can be taken out before the group is named. A group of one face cannot lose it: the call throws `people.invalid`. That call groups faces again through the same writer as `readFaces()`, so it waits for a pass your app is running.
- Each `PersonSummary` remembers what was shown. An edit made from it throws `people.changed` once the group or the people have changed since, and writes nothing: read `people()` again.
- A name someone else has is refused with `people.name_taken`. To say a group is someone already named, merge it into them.
- People Photos names are listed too, and can be renamed, corrected and merged like anyone else. The first edit makes them someone of the record.
- As for a search, photos the person stopped sharing leave the index before people are read, so their faces never show. A correction about a face that has left is refused with `people.changed`.
- What the person said is kept in `PoolConfig.people`, a JSON file in the config's directory in the standard setup. It points at faces by photo and place in the photo, so it holds when faces are read again or by another model.

## Search by person

```swift
var query = PhotoQuery()
query.people = ["Maya"]
query.alone = true                               // nobody else in the photo
let matches = try await photos.search(query)
```

`query.people` takes a person's name, their id, `me`, or the id of a group nobody has named yet, so a tap on any row of `people()` can show that row's photos:

```swift
query.people = [person.id]                       // "p3", or "g12" for a group nobody named
```

`query.peopleMatch = .any` finds photos of any of the people named, where the default `.all` asks for every one of them. With `alone`, a photo that shows only people from the list, two of them say, is still theirs alone.

A group's id holds only until faces are grouped again, after `readFaces()` reads new photos or after an edit. Then the id has either gone or names the group as it is now, which may hold more faces or fewer than the row showed. Naming a group also retires its id: search by the name. Read `people()` again for the ids as they are.

A name or id nobody goes by throws `people.unknown_person`. Without `config.faces`, a query that names someone throws `not_supported`.
