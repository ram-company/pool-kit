# Profile

Read what a person's photos say about them on the device, rank your own items by how well they fit, and share only what the person approves. Experimental and not yet calibrated.

> Warning:
> Profile is experimental and not yet calibrated in PoolKit 0.6.0. The scorers were trained on public images. Probabilities use assumed rates, and stability on one library does not establish accuracy. Nothing here is a measure of accuracy for real people. The values and their names may change in a later release without a major version.

`PhotoIndex.profile(_:)` reads what a person's photos say about the traits of a fixed catalog: whether they have a dog, cook at home, go hiking. `PhotoIndex.fit(of:)` ranks your app's own items by how alike the person's photos are to each. Both run on the device, and nobody is asked anything to make them. Only what the person approves can leave the phone.

## Read a profile

```swift
let profile = try await photos.profile()   // every trait of ProfileCatalog.current
for entry in profile.entries {
    print(entry.trait.id, entry.value.label(for: entry.trait), entry.coverage)
}
```

- Each entry's `value` is a `ProfileValue`: a `probability` for a yes-or-no trait, a `choice` or a `selection` over its options, a `level`, or `unknown` with its reason. An unknown is never a low probability standing in for "not known".
- No model runs and no picture is loaded: the vectors the index already holds are read once and scored by small scorers that ship with PoolKit. It needs SigLIP 2, the standard search model. Another search model throws `not_supported`.
- Photos and Live Photos count, never screenshots, videos or screen recordings. A day counts once however many photos it holds, and faces, people, the text in photos and places finer than the country are never read.
- `examples` holds the ids of a few of the person's photos behind a value, for thumbnails beside it.
- Travel abroad is left out of the launch catalog until place names are installed.

## While the library is still indexing

A profile does not wait for indexing. By default a pass indexes newest first (`index(startingWith:)` can put other photos first), so the profile is read from the most recent stretch the index holds, and each entry's `coverage` says how much of its own time window that is. Read it again as indexing goes on, until the entry `isSettled`.

- A value that says something shows comes early, but it can still fall as older photos are read: it is the share of days that show the thing.
- A value that rests on something not showing, such as a "no", needs nine tenths of the past 52 weeks to be read. A new pet (`pets.new`) needs nine tenths of all its 78 weeks, and travel abroad of its whole three years. Until then the value is `unknown(.stillIndexing)`, or `unknown(.tooFewPhotos)` once the pass is complete. Once enough is read, the reasons an answer stays unknown are `tooFewPhotos`, `needsLocation` and `noEvidence`.
- While a pass is paused for heat or power, the values that wait stay `stillIndexing`, and `status` says why.

## Rank your own items

```swift
let items = [
    FitItem(id: "boots", text: "hiking boots"),
    FitItem(id: "espresso", text: "espresso machine"),
    // 20 to 500 items, each a few words or a picture
]
let fits = try await photos.fit(of: items)
let preselected = fits.likely   // the ids that fit, best first
```

- A fit ranks the items by how alike the person's photos are to each, from 0 to 1, as a search does. It is not a finding about the person: nothing was measured that says a high fit means the item is true of them.
- Each item is embedded with the search model, so `fit(of:)` needs a completed `prepare()`, even though since 0.5.10 the model's compile can start before the download ends. Like `profile(_:)`, it needs SigLIP 2.
- With under 30 days of photos indexed, every item is `unsure` and `fits.unknown` says why. An item can read `unlikely` early and rise as more is indexed; `likely` does not fall.

## Share only what the person approves

A profile and fits stay on the device: neither can be encoded. A profile's `examples` are ids of the person's photos, while a fit's entries carry only your own item ids. To send any of it, show it to the person first:

```swift
var review = ProfileReview(profile)
// Bind a screen to review.items: the person turns off what to keep, or corrects a value.
review.setShared(false, for: .dog)
let shared = review.approved()   // a SharedProfile, the only form that can be encoded
```

`FitReview` and `SharedFit` do the same for fits. The types keep anything from being encoded except through `approved()`, but they cannot tell whether a screen was shown or a button tapped: consent is your app's to obtain.

## Privacy

The photos, their vectors, the profile and the fits are sent nowhere. With a publishable key, the License Check counts a profile as a use, as it does a search, and sends only what it always sends. See [Privacy](doc:Privacy).
