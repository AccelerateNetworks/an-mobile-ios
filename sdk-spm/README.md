# Bundled Linphone SDK (5.5.46-an2-sync1)

Our own build of the Linphone SDK with the an-tunnel client and our liblinphone
patches, packaged as a local Swift package so Xcode Cloud can build the app
without access to any other machine.

- Built from an-tunnel `main` (see `linphone-sdk-swift-ios/VERSION`).
- sync1: liblinphone relinked (device and simulator) with the history import, sent copy and picture/group
  import patches (0005, 0006, 0007); LinphoneWrapper.swift has their API.
- Debug symbols (dSYMs) are stripped so every file stays under GitHub's 100 MB
  limit; they are archived outside the repo for crash symbolication.
- To update: build the SDK, strip dSYMs from each `.xcframework` (and the
  `DebugSymbolsPath` keys in its `Info.plist`), re-zip with
  `ditto -c -k --keepParent`, and replace `linphone-sdk-swift-ios/`.
