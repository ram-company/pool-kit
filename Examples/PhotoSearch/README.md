# PhotoSearch

A one-screen iOS app built on PoolKit's public API, searching the person's own photo library on the device. It shows:

- asking for Photos access, full or limited
- the model download and indexing progress
- a search field and a grid of matches, each with the reasons it matched
- people, once the app gives PoolKit a face model
- a watch for receipts, checked after every pass

The project takes PoolKit from this repository (`../..`) as a local package, as an app that adds PoolKit takes it by URL.

## Run it

1. Open `PhotoSearch.xcodeproj` in Xcode.
2. For a device, pick your team under Signing & Capabilities and change the bundle id, `com.example.PhotoSearch`, to one of yours. The project has no team. The Simulator needs neither change.
3. Run on iOS 18 or later. The first launch downloads the search model, then indexes the library.

The first build asks you to trust three Swift macros from a dependency, SQLiteData: `PerceptionMacros`, `StructuredQueriesMacros` and `StructuredQueriesSQLiteMacros`. Choose "Trust & Enable" for each.

No publishable key is needed: PoolKit never runs the License Check in Debug builds, the Simulator or unit tests.

## Faces

PoolKit ships no face model, so `FaceModel.setup(in:)` returns nil and the screen shows no people. Return a `FaceSetup` there to read faces: `.openModel("sface", in: directory)` for an open model already installed in `directory`, or the setup a face model's adapter package gives.

## Build it without Xcode's prompts

CI builds the sample on every pull request with this command, from this folder:

```sh
xcodebuild -project PhotoSearch.xcodeproj -scheme PhotoSearch -destination generic/platform=iOS \
  -skipMacroValidation CODE_SIGNING_ALLOWED=NO build
```

`-skipMacroValidation` stands in for the "Trust & Enable" prompts, which nobody can answer on a build machine. `CODE_SIGNING_ALLOWED=NO` builds without a team.
