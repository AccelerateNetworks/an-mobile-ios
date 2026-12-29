# Bundled Linphone SDK (5.5.46-an2-sync4)

Our own build of the Linphone SDK with the an-tunnel client and our liblinphone
patches, packaged as a local Swift package so Xcode Cloud can build the app
without access to any other machine.

- Built from an-tunnel `main` (see `linphone-sdk-swift-ios/VERSION`).
- sync1: liblinphone relinked (device and simulator) with the history import, sent copy and picture/group
  import patches (0005, 0006, 0007); LinphoneWrapper.swift has their API.
- sync2: liblinphone relinked again (device and simulator) with 0008 (indexes for the history import lookups)
  and 0009 (a 401/407 without a challenge on a MESSAGE that carried cached credentials is sent once more without
  them, and a MESSAGE still waiting for credentials after 30 s fails), and the date change now numbered 0011.
  No API change.
- sync3: adds 0010 (history import batches look each chat room id up once and write each room's last message
  and update time once per batch); keeps 0011 (dates read from the SQLite database by calendar arithmetic
  instead of timegm(), which checks the timezone on every row). No API change.
- sync4: adds 0012 (`liblinphone-0012-register-keeps-call-id.patch` here): an account keeps one REGISTER Call-ID
  for the life of the install, so a REGISTER through a new path (tunnel on or off, network back, core restart)
  replaces the registration made through the old one instead of leaving it on the PBX. No API change. Kill switch
  `[sip] an_keep_register_call_id=0`.
- Debug symbols (dSYMs) are stripped so every file stays under GitHub's 100 MB
  limit; they are archived outside the repo for crash symbolication.
- To update: build the SDK, strip dSYMs from each `.xcframework` (and the
  `DebugSymbolsPath` keys in its `Info.plist`), re-zip with
  `ditto -c -k --keepParent`, and replace `linphone-sdk-swift-ios/`.
