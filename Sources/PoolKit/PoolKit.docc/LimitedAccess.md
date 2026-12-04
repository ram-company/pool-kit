# Selected photos

When a person shares only some photos with your app, PoolKit indexes exactly those, and search never shows a photo that left the selection.

On iOS and visionOS a person can share only some photos with your app (`PhotoLibrarySource.access == .limited`). PoolKit indexes exactly those:

- Each pass lists the current selection, removes photos that left it before any model work, and embeds only what is new. Photos' history of changes does not say which photos are shared, so a pass under selected photos lists the selection every time.
- Search never shows a photo that left the selection, even before the next pass.
- Moving to full access later re-embeds nothing: the next pass keeps every photo already indexed.

macOS has no selected-photos mode.

## Show the state and offer more photos

`PhotoLibrarySource` is in the `PoolPhotoLibrary` product, which `import PoolKit` does not bring in: add it to your target next to `PoolKit`.

```swift
import PoolKit
import PoolPhotoLibrary

let shared = await PhotoLibrarySource.readableCount()     // "12 photos are available"
let changes = PhotoLibrarySource.changes()                // before the picker, so its closing is heard
Task {
    for await _ in changes {                              // selection edits and the picker closing
        do throws(PhotoIndexError) {
            try await photos.index()
            // search again: results shown before the change may hold a photo no longer shared
        } catch {
            // access may have been taken away meanwhile: show error.suggestion
        }
    }
}
if PhotoLibrarySource.access == .limited {
    await PhotoLibrarySource.presentPicker(from: viewController)  // "Add more"
}
```

- `readableCount()` is how many photos and videos your app can read now: the selection, the whole library under full access, none otherwise. It never prompts.
- `changes()` fires when the library changes: new photos, edits, iCloud downloads, the person's selection, and the picker closing.
- `presentPicker(from:)` lets the person change which photos they share. It is on iOS and visionOS only, does nothing unless access is limited, and returns when they close the picker.

A pass that is running when the selection changes reads the library once more before it returns; search never shows a photo that left the selection either way.

## The system's own prompt

Without `PHPhotoLibraryPreventAutomaticLimitedAccessAlert` set to `YES` in your app's Info.plist, the system asks the person once per launch whether to select more photos, the first time the app reads the library. Set the key when your app offers its own "Add more" button; leave it out when it has none, so the person still has a way to share more.

Only Settings can turn selected photos into full access.

## What still needs full access

Changing the library through `PhotoLibrarySource` (delete, favourite, hide, albums) needs full access.

## While the library cannot say

When access is denied, restricted or not asked yet, or the library is unavailable, PoolKit cannot tell which photos the person shares. `search` then throws a `source` error such as `source.access_denied` instead of showing photos, and keeps the index for when it can. A pass is as careful: a library that is unavailable while `index` lists it makes the pass throw `indexing.source.unreadable`, and no photo is removed. A listing that is stopped partway, because the pass was cancelled, is never read as a smaller selection either. An empty selection is different: it is a selection, so nothing is withheld and the index simply holds no photo of the library.
