<p align="center"><img src=".github/icon.png" width="128" height="128" alt=""></p>

<h1 align="center">Messenger X</h1>

<p align="center">A tweak for Messenger on iPhone. It keeps you signed in after you sign Messenger yourself, shows each message once, opens Facebook links in Facebook X and keeps calls ringing through.</p>

<p align="center">
  <a href="https://github.com/Father-Web3/messenger-x/releases/latest"><img src=".github/buttons/download.svg" height="44" alt="Download"></a>
  <a href="https://fatherlab.dev/#/app/messenger-x"><img src=".github/buttons/feather.svg" height="44" alt="Install with Feather"></a>
  <a href="https://fatherlab.dev"><img src=".github/buttons/website.svg" height="44" alt="fatherlab.dev"></a>
</p>

<p align="center">Version 2.0.5 · for Messenger 589.0.0 · iOS 15.1 or later · free and open source (GPL-3.0) · made by <a href="https://fatherlab.dev">Father Lab</a></p>

## What it does

- **Stays signed in.** A re-signed Messenger loses Meta's keychain group and app groups, so it forgets your login. Messenger X moves both to the ones your certificate has.
- **Each message once.** Extra pushes that only the App Store Messenger may hide are taken away as soon as they arrive, and Meta's late "Sent a message." copy is dropped, even when several pushes arrive at once. This needs the notification helper.
- **Facebook links in Facebook X.** Reels, posts and videos you tap in a chat open in Facebook X, at the post.
- **Calls that ring through.** Messenger is kept awake while a call rings, so answering or hanging up reaches iOS in time. When Messenger tells iOS about the same call twice, the call keeps ringing normally instead of Messenger treating it as refused.
- **Settings and diagnostics.** Press and hold the Menu tab at the bottom right, or anywhere with two fingers. Share Diagnostics makes a report with no message text, names or links.

Hide Seen and the other extras from earlier versions come back in the next versions.

## Install with Feather

1. Get your own copy of **Messenger 589.0.0** as a decrypted IPA. Messenger X is made for this exact version.
2. Download **MessengerX-2.0.5.zip** from [Releases](https://github.com/Father-Web3/messenger-x/releases/latest) or [fatherlab.dev](https://fatherlab.dev/downloads/MessengerX-2.0.5.zip) and unzip it.
3. In **Feather**, import the IPA, add **MessengerX.dylib** as a tweak, then sign and install.
4. Open Messenger and **press and hold the Menu tab** at the bottom right to open Messenger X settings.

Feather adds tweaks to the app itself, not to its notification extension, so the notification
helper (`MessengerXNotify.dylib`) can't be added there. Without it, Messenger X still works, but notifications may come without the message text. To include the helper, build
the IPA as shown below and sign that IPA in Feather. Message text in notifications also needs a certificate with an app group, so the app and its extension can share data.

The same steps are on [fatherlab.dev](https://fatherlab.dev/#/app/messenger-x).

## Build

Use [Theos](https://theos.dev): on macOS with Xcode, or on Linux with an LLVM toolchain for iOS and
the iPhoneOS 16.5 SDK.

```bash
export THEOS=~/theos
make -C messengerx FINALPACKAGE=1
make -C messengerx-notify FINALPACKAGE=1
```

Then make the IPA from your own decrypted copy of Messenger:

```bash
cp tools/messengerx.example.json messengerx.json   # set "base" to your IPA
python3 -I tools/package_ipa.py messengerx.json
```

To use the ready-made libraries from Releases instead of building them, point each `"file"` in
the config at the downloaded `.dylib`. `tools/package_ipa.py` adds the libraries and one load
command each to your IPA and copies every other file byte for byte.

## How it works

- `messengerx/` builds `MessengerX.dylib`, loaded into Messenger. `messengerx-notify/` builds `MessengerXNotify.dylib`, loaded into Messenger's notification extension. `shared/` holds the code both use: hooks, symbol rebinding, the sideload fix, the settings screen and the diagnostics log.
- Hooks go only through Apple's Objective-C runtime (`shared/FLHook`) and dyld's symbol tables (`shared/FLRebind`). No Substrate, fishhook or other third-party code is used.
- **Sideload fix** (`shared/FLSideload`): Messenger's code asks for Meta's own keychain group (`T84QZS65DQ.platformFamily`) and app groups, which a re-signed app doesn't have. Keychain requests go to the app's default keychain group, because iOS only accepts a group the signature lists word for word, and a certificate entry like `TEAMID.*` is not one. Each of Meta's app groups becomes a folder of the same name inside the app group your certificate has, and Meta's app-group settings are stored there too.
- **Notifications:** a push Meta's code wants hidden is handed back silently and removed. iOS can run several pushes at once, so each one is tracked on its own, and Meta's message counts only once iOS confirms it was posted. Meta's 32-second "Sent a message." backup is dropped when that chat's message was shown, by this push or another one. A push Meta shows with the server's generic text is hidden when the chat's message is already on screen.
- **Links:** Facebook reels, posts and videos open in Facebook X through `fb://facewebmodal/f?href=`.
- **Calls:** Messenger is kept awake while a call rings, and for a few seconds after it connects or ends. Messenger often reports an incoming call to iOS twice; iOS refuses the second report because it already shows the call, so Messenger is told the repeat went through (switch: Fix repeated call reports). The diagnostics log each report, what iOS passes to Messenger (Answer, Decline) and what Messenger asks of iOS, without names or numbers.
- **Diagnostics:** the report contains no message text, names or links. A copy is kept in the Files app (On My iPhone > Messenger X) when the app has file sharing on.

## Contact

Questions, bug reports or ideas: [owner@fatherlab.dev](mailto:owner@fatherlab.dev). You can also open an [issue](https://github.com/Father-Web3/messenger-x/issues), or join the [Telegram channel](https://t.me/+4e7oSEicu_xmYTdi) for updates and to get in touch.

## License

Copyright (C) 2026 Father Lab. Messenger X is free software under the
[GNU General Public License v3.0](LICENSE) (GPL-3.0-only): you can use, study, change and share it.
If you share a changed version, it has to stay under GPL-3.0 with its source code and keep the
copyright notices. The Father Lab name and icons aren't covered by the license; see
[NOTICE.md](NOTICE.md), which also has the trademark notes.
