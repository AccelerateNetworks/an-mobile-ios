# Bundled Linphone SDK (5.5.46-an2-sync9)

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
- sync5: belle-sip.framework relinked with the an-tunnel client from an-tunnel `sdk-next` (main + `udp-transport` +
  `mp-engage`): during calls each tunnel path carries its datagrams over an encrypted UDP leg when the server offers
  one (TLS stays the control channel and the fallback; servers without UDP keep everything on TLS), and path 0
  moves back to its own network when it was riding path 1's. linphone.framework relinked with the same liblinphone
  as sync4 (0005-0012) plus 0013 (`liblinphone-0013-tunnel-udp-setting.patch` here): `[tunnel] an_udp=off` turns
  the UDP legs off, `auto` turns them back on; without the key the library default (auto) applies. Both slices of
  both frameworks are signed with their bundle identifiers (`org.linphone.belle-sip`, `org.linphone.linphone`).
  The tunnel client lives in belle-sip.framework on iOS (linphone.framework calls into it), so a tunnel change
  means relinking belle-sip, then linphone against the new belle-sip. No API change.
- sync6: linphone.framework relinked (device and simulator) with the same liblinphone as sync5 plus 0014
  (`liblinphone-0014-quality-report-loss-percent.patch` here): call quality reports (vq-rtcpxr PUBLISH at hang-up)
  print NLR/JDR as percent instead of a 0-1 fraction in 0.1 steps, mark the LinphoneExt line `AN=1`, and add an
  `ANRtp: RXPKT= LOST= LATE= DISC=` line with the audio stream's receive counters. belle-sip.framework is sync5's,
  unchanged. Both slices re-signed as `org.linphone.linphone`. No API change.
- sync7: belle-sip.framework relinked (device and simulator) with the same objects and tunnel client as sync6
  plus `belle-sip-0006-tunnel-channel-read-all-waiting-datagrams.patch` (here): the tunnel channel's polling timer
  reads every waiting SIP datagram (up to 64) per core iteration instead of one, so a burst of tunnelled NOTIFYs
  no longer holds up a CANCEL behind it. Only `tunnel_polling_timer` changes; exported and imported symbols are
  sync6's. linphone.framework is sync6's, unchanged. Both slices re-signed as `org.linphone.belle-sip`.
  No API change.
- sync9 (the name sync8 is kept for another SDK line): linphone.framework relinked (device and simulator) with
  the same liblinphone as sync7 plus 0015 (`liblinphone-0015-tunnel-register-wait.patch` here): while SIP is to go
  through the tunnel and the tunnel is still connecting (client started less than `[tunnel] an_register_wait_ms`
  ago, default 4000, 0 = off), an account does not REGISTER yet. Once the tunnel is connected it registers once,
  through it; if the tunnel is not up by the deadline it registers directly, as before. In auto mode the account
  also waits while the UDP check runs (at most as long), then registers directly or through the tunnel as the check
  decides. A network change no longer sends one REGISTER directly and the same one through the tunnel a moment
  later on the same Call-ID.
  TunnelManager.cc, linphone_tunnel.cc (TunnelManager's layout changes) and account.cpp are recompiled.
  belle-sip.framework is sync7's, unchanged. Both slices re-signed as `org.linphone.linphone`. No API change.
- Debug symbols (dSYMs) are stripped so every file stays under GitHub's 100 MB
  limit; they are archived outside the repo for crash symbolication.
- To update: build the SDK, strip dSYMs from each `.xcframework` (and the
  `DebugSymbolsPath` keys in its `Info.plist`), re-zip with
  `ditto -c -k --keepParent`, and replace `linphone-sdk-swift-ios/`.
- After any relink, re-sign every slice of every changed framework with
  `codesign -f -s - --identifier <its CFBundleIdentifier>` and check `codesign -dv` shows that identifier:
  the linker's own ad-hoc identifier is kept by export and refused at upload.
