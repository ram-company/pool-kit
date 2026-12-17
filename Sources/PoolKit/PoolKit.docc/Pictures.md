# Pictures

Show the photos a search finds: one call for a thumbnail, a stream for a grid that shows something at once and then the sharp picture, and prefetching for scrolling. PoolKit keeps the thumbnails for you.

A match keeps its source's own photo, so you show it through the same `PhotoIndex` that found it. This works for every source the index reads: the Photos library, a folder, or your own.

```swift
let image: CGImage = try await photos.thumbnail(for: match.photo, fitting: CGSize(width: 300, height: 300))
```

`fitting` is a box in pixels: multiply a view's size by the screen's scale. The picture fits inside it, both ways, with its shape kept, and is never larger than the photo.

## How a picture is found

1. In memory: the thumbnails shown most recently, bounded by their decoded size.
2. On disk: every small thumbnail PoolKit has loaded, in the `Thumbnails` folder of the config's directory. They survive a relaunch, so a grid fills at once the second time.
3. From the photo's source, when neither has it: the copy on the device first, and iCloud only for a photo that is not on it. What is loaded is kept on the way back, with a small copy beside a larger picture for the next grid.

Callers asking for the same picture at the same time share one load. It stops when the last of them is cancelled.

## A grid

A cell asks for a stream: a smaller thumbnail first, marked degraded, then the sharp picture. The smaller one is the kept one. For a photo never shown, the Photos library gives its small copy on the device, so a tile is not empty while a larger picture loads or comes from iCloud.

```swift
do {
    for try await step in photos.images(for: match.photo, fitting: cellPixels) {
        cell.show(step.image, blurry: step.isDegraded)
    }
} catch {
    cell.showPlaceholder(retry: error.isRetryable)
}
```

When the stored thumbnail is already the size asked for, it is the only step. The stream ends after the sharp step, or throws the `PhotoIndexError` that kept the sharp step from coming. A degraded step that came first stays on screen, so the cell keeps it or its placeholder:

| Code | What happened | Retryable |
|---|---|---|
| `picture.not_on_device` | The photo is only in iCloud and was not fetched: the source does not fetch, or there is no network | yes |
| `picture.timed_out` | The source did not answer in time | yes |
| `picture.missing` | The source no longer has the photo, or the person no longer shares it | no |
| `picture.unreadable` | The source gave something that is not a picture | no |
| `picture.invalid_size` | `fitting` has no pixels: zero, negative or not finite | no |

A size of no pixels is refused the same way by `thumbnail(for:fitting:)`, so a cell laid out before it has a size learns why instead of waiting for a picture that never comes. Cancel the task that reads the stream when the cell is reused: the loop ends without an error, and the load stops unless another caller waits for it.

As the grid scrolls, prefetch the rows about to appear and cancel the ones that left:

```swift
photos.prefetchThumbnails(for: upcoming.map(\.photo), fitting: cellPixels)
photos.cancelPrefetch(for: scrolledAway.map(\.photo), fitting: cellPixels)
```

Prefetching loads at a low priority and asks the source to get those pictures ready.

### Photos the index has not listed yet

A grid of the whole Photos library shows photos taken since the last index pass. Make their record with `PhotoLibrarySource.record(for:)`: it is the record the index lists for that photo, keyed and signed the same way, so its pictures load through `PhotoIndex` and are kept under the key the index uses later. Its caption, keywords and rating are left empty, since Photos looks them up one photo at a time.

```swift
let photo = PhotoLibrarySource.record(for: allPhotos.object(at: indexPath.item))  // a PHAsset from your fetch
for try await step in photos.images(for: photo, fitting: cellPixels) {
    cell.show(step.image, blurry: step.isDegraded)
}
```

## Before the picture arrives

Three synchronous calls give a cell something to show before any load, from memory only, so they are safe on the main thread:

```swift
cell.image = photos.cachedThumbnail(for: match.photo, fitting: tile)   // the picture itself, when in memory
cell.backgroundColor = photos.averageColor(of: match.photo)            // a CGColor, for a photo shown before
cell.image = photos.tinyThumbnail(of: match.photo)                     // a 48 px square, when kept
```

`cachedThumbnail(for:fitting:)` is the picture a load at the same size left in memory. A tile that scrolls back on screen shows it in the same frame, with no flash of its colour first; it gives nil for a size never loaded and once the picture has left memory, and then the colour and the stream take over.

`averageColor(of:)` is the photo's average colour, taken when its thumbnail was stored, so a grid never shows an empty grey square for a photo it has shown before.

`tinyThumbnail(of:)` reads a table of 48 px squares of every stored photo, and gives one only when it is already in memory, so it never waits on the disk. The table is off unless you turn it on: it holds a square for every photo, and in the Pool app it raised memory at the peak of a fast scroll by enough that the app keeps it off too. Turn it on through PoolKit's store when your grid scrolls fast enough to outrun every other tier:

```swift
config.thumbnails = FileThumbnailStore.shared(directory: cachesFolder, limits: FileThumbnailStore.Limits(tinyThumbnails: true))
```

All three read memory only and never ask the source: they give nil until a picture call has checked, since the library last changed, that the person still shares the photo, and a loss of access shows at the next picture call.

## Memory

Set `memoryPolicy` when the system warns that memory is low and when your app moves to the background:

```swift
photos.memoryPolicy = .conserving   // a quarter of the memory, no prefetching
photos.memoryPolicy = .minimal      // nothing kept in memory; thumbnails on disk stay
photos.memoryPolicy = .normal       // back in the foreground
```

A change only frees memory. Thumbnails on disk are kept under every policy.

## Selected photos

A picture never outlives the person's choice. Before a thumbnail is served from memory or disk, and before a picture that was still loading is kept, PoolKit checks which photos the person shares now. A photo that left their selection throws `picture.missing`, from the stream too, and its thumbnails are deleted from memory and disk. A photo deleted from the library leaves the thumbnails at the next index pass. See [Selected photos](doc:LimitedAccess).

## What is kept on disk

The thumbnails folder holds small pictures of the person's photos, so PoolKit keeps it out of device backups. It has a size limit, and nothing is written while the device is short of free space. When it is full it keeps what it has rather than starting over, so a grid never empties at once; the memory tier keeps working.

## Bring your own store

`PoolConfig.thumbnails` is any `ThumbnailStore`. Give your own to keep thumbnails in your app's cache, or PoolKit's own with other limits. `FileThumbnailStore` is in the `PoolThumbnailsFile` product, which `import PoolKit` does not bring in: add it to your target.

```swift
import PoolThumbnailsFile

var config = PoolConfig.standard(directory: directory)
config.thumbnails = FileThumbnailStore.shared(
    directory: cachesFolder,
    limits: FileThumbnailStore.Limits(memoryBytes: 24 * 1024 * 1024, diskBytes: 128 * 1024 * 1024))
```

A store only keeps and gives back pictures; `PhotoIndex` decides who may see them and tells the store what to forget. Each key names the photo's source, its id, the version of its pixels, the size and the framing, so an edited photo or another size never finds the wrong picture.

## Bring your own loading

Pictures come from the photo's source, the same one that indexes it: `PhotoIndex` asks it for `image(for:longSide:)` and keeps the answer.

For the Photos library, hand the source the caching image manager your app already uses. The pictures it prepares then serve PoolKit too, and `prefetchThumbnails` preheats through it. `PhotoLibrarySource` is in the `PoolPhotoLibrary` product: add it to your target.

```swift
import Photos
import PoolPhotoLibrary

let manager = PHCachingImageManager()
config.photoLibrary = PhotoLibrarySource(images: .photoKit(manager))
```

Any `ImageLoading` works in its place; see [Indexing](doc:Indexing).

For photos that are not in the Photos library, from your server, your image pipeline or a cache you already have, give the config a source that answers it:

```swift
struct MyPhotos: AssetSource {
    let id = "my-photos"
    func requireAccess() throws(SourceError) { }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await myCatalog.records() }

    func image(for photo: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        guard let image = await myPipeline.picture(id: photo.id, longSide: longSide) else { throw .missing }
        return image
    }

    // Optional: get a grid's next rows ready, as prefetchThumbnails asks.
    func startPreheating(_ photos: [PhotoRecord], longSide: CGFloat) { myPipeline.warm(photos.map(\.id), longSide) }
    func stopPreheating(_ photos: [PhotoRecord], longSide: CGFloat) { myPipeline.cool(photos.map(\.id)) }
}
```

Everything above still holds for such a source: the stored thumbnails, the shared loads, the memory policy and the selection rules. 
## Errors

A picture that cannot be loaded throws a `picture` error, from `thumbnail(for:fitting:)` and from the stream alike: `picture.missing` for a photo its source no longer has or the person no longer shares, `picture.not_on_device` for one only in iCloud that was not fetched, because the source does not fetch or there is no network, `picture.timed_out` or `picture.cancelled` for a load to try again, and `picture.invalid_size` for a size of no pixels. See [Errors](doc:Errors).
