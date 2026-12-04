Vendored from `jkrukowski/swift-sentencepiece` 0.0.6.

Only the iOS device, iOS simulator, visionOS device, visionOS simulator and macOS arm64 static library slices are kept here; the macOS slice is the arm64 half of the macOS slice in the xcframework 0.0.6 pins (release asset 0.0.5, the same build the iOS and visionOS slices came from). SearchEngineKit calls the C adapter through `@_silgen_name`, so the slices carry no headers: a host that links this XCFramework as the package's binary target gets no `include/module.modulemap` from it that could collide with another static XCFramework's.

The static library is Google's SentencePiece compiled with the libraries in its `third_party` folder (Protocol Buffers lite, Abseil, Darts-clone, esaxx). `LICENSE.md` covers the wrapper; `upstream/` holds those libraries' licence texts, taken from SentencePiece v0.2.0 because the build does not record its revision. `THIRD_PARTY_NOTICES.md` reproduces them all.
