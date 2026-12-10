# AGENTS.md — Pairline

Instructions for AI coding agents (Claude Code, Codex, …) and for humans working in this repo.
Read this file first, then `docs/ROADMAP.md` to find the current milestone.

## What Pairline is

Pairline lets an iPhone use the SIM card of a nearby Android phone: calls, SMS, contacts,
call log, USSD codes and phone status, relayed over an end-to-end encrypted link between the
user's own two phones (Bluetooth LE for control, local Wi-Fi for audio and files).

- `android/` — the **bridge** app, installed on the Android phone that holds the SIM. **Free.**
- `ios/` — the **remote** app on the iPhone. Free download; paid features through **Apple In-App Purchase**.
- The code is public so users can audit it. License: **FSL-1.1-ALv2** (`LICENSE.md`): anyone may
  read, build and modify it for non-competing use; nobody else may sell it or a competing
  product; each release becomes Apache-2.0 two years after we publish it.

## Non-negotiable rules

These are promises to users. Breaking one blocks a release. If a task seems to need breaking
one, stop and ask the maintainer instead of working around it.

### Privacy

1. **User content never leaves the user's own two devices.** SMS text, phone numbers, contacts,
   call log, call audio, files and one-time codes travel only over the encrypted Pairline link
   between the paired phones. Never send them to any server, and never write them to logs.
2. **No accounts and no Pairline backend in v1.** The apps make no requests to our servers. The only
   outside parties are Apple (App Store / StoreKit) and RevenueCat, for purchases only (D-111: an anonymous ID and
   the purchase record, set up and checked as that entry says), on the iPhone, and, on Android, GitHub for the daily
   update check, which the user can turn off (D-041; it sends nothing about the user). The opt-in
   internet-sharing feature (M8, `netshare`) forwards the iPhone's own traffic. Opt-in Cloud mode adds the user's own
   iCloud (D-092) and, only if the user sets one up, the user's own relay server (D-106, `relay/`), which passes along
   the phones' end-to-end encrypted session without being able to read it; neither is ours. Android network code lives
   only in `update/`, `link/wifi/`, `link/remote/`, `netshare/` and `privileged/adb/` (this phone's own Wireless
   debugging, 127.0.0.1 only, D-054) (`.github/scripts/network-code-check.sh`).
3. **No analytics, ads, crash-reporting, attribution or IP-geolocation code.** No Firebase, Sentry,
   AppsFlyer, ipinfo-style lookups, etc.
4. **`docs/PRIVACY.md` lists every data flow and permission.** A change that adds or changes a data
   flow or permission must update `PRIVACY.md` in the same change.

### Security

5. **Never change system settings the user didn't ask for.** The one exception (D-059, the maintainer's
   decision): once the user has set up Talk on iPhone and while it's on, Pairline turns Developer options,
   USB debugging and Wireless debugging back on whenever its helper needs them (after a restart, or when
   Android switched them off), and keeps debugging authorizations from expiring. Turning Talk on iPhone off
   or "Forget pairing" ends this and returns the permission. The iPhone's internet switches (D-073, the maintainer's
   decision) are the user asking: while Talk on iPhone's helper runs, the Android phone's hotspot, Bluetooth
   tethering, mobile data and data SIM change when, and only when, the user flips that switch on the iPhone; the
   same holds for the ringer mode and Find phone's alarm volume (put back after), D-074, and for turning Bluetooth
   off and on when it's stuck, only with the user's opt-in in Settings › Advanced (D-078).
   Nothing else is ever changed.
6. **Never install updates silently.** Android updates go through the system package-installer
   confirmation. Privileged (shell/root) access must never be used for `pm install`.
7. **Privileged access is optional and fenced.** Shell access comes only through Pairline's own helper,
   started through Wireless debugging that the user turned on and paired (or from the user's computer),
   never through a third-party app (D-054, replacing Shizuku); root is never required. On a rooted phone the user
   may instead turn on Settings › Advanced › Root mode (D-075): the same helper, started as the shell user through
   the phone's own `su`, never as root. All privileged
   calls live in one small module (`privileged/`) with an explicit allowlist of operations, validate every
   argument, and accept calls only from our own UID. The helper runs only while Talk on iPhone needs it and
   stops at every restart. The helper may grant Pairline itself WRITE_SECURE_SETTINGS (Talk on iPhone only,
   D-059); Pairline uses it only for the debugging settings in rule 5. The helper's tethering, mobile-data and
   data-SIM operations (D-073) accept only the Wi-Fi hotspot and Bluetooth tethering kinds and an active SIM, and run
   only for the iPhone's switches in rule 5. It may give Pairline itself the WRITE_SMS app-op (Talk on iPhone only,
   D-074), used only to mark messages read that the user read on the iPhone.
8. **Crypto only as specified in `docs/PROTOCOL.md`,** using platform primitives (Android JCA,
   iOS CryptoKit). No home-made algorithms. Any wire-format change bumps the protocol version and
   updates `PROTOCOL.md` and the shared test vectors.
9. **Logs stay readable by the user.** They are local, redacted (no phone numbers, emails,
   MAC addresses or message text), and shared only by an explicit user action that shows the exact
   text first. Never encrypt logs to a key the user doesn't hold.
10. **Original code only.** Never copy, paste or translate code from another app.

### Business rules

- The Android app is free: no license checks, paywalls, accounts or purchase code.
- All payments happen in the iOS app through **RevenueCat** (StoreKit 2 underneath, D-111). Access is RevenueCat's
  entitlements (`full_access`, `cloud_mode`) together with the Apple-signed transactions on the device, so it holds
  when RevenueCat can't be reached. RevenueCat's SDK is the app's only third-party code: pinned, set up to send as
  little as it can, and checked by `ios-policy-check.sh`.
- iOS pricing: 7 free days through a free "7-day Trial" item, then a one-time $9.99 purchase (D-017, D-036).
  Cloud mode (remote mode) is included in the trial; at the first purchase it can be added as Full Access + Cloud mode
  for $19.99 (`app.pairline.ios.fullcloud`, about 33% off the two apart, the saving computed from the store's prices),
  or bought later as a one-time $19.99 add-on (`app.pairline.ios.remote`) sold only after Full Access (D-093, D-098).
  Demo mode is always free (D-020).

## Tech stack

|                | Android (bridge)                                    | iOS (remote)                                   |
|----------------|-----------------------------------------------------|------------------------------------------------|
| Language       | Kotlin                                              | Swift                                          |
| UI             | Jetpack Compose                                     | SwiftUI                                        |
| Minimum OS     | Android 9 (API 28; D-038)                           | iOS 16                                         |
| Target         | latest (API 36)                                     | latest                                         |
| Build          | Gradle, Kotlin DSL + version catalog, JDK 17        | Xcode + XcodeGen (`ios/project.yml`)           |
| Key frameworks | Telephony/SmsManager, InCallService (companion), BLE GATT server, Wireless debugging helper (optional; BoringSSL for its pairing) | CallKit, CoreBluetooth, AVAudioSession, CryptoKit, StoreKit 2, RevenueCat (purchases only, D-111) |

Every new dependency gets an entry in `docs/DECISIONS.md`: why it's needed, its license, and
confirmation that it makes no network calls of its own.

## Repo layout

```
android/        Android bridge app (Gradle project) — created in M0
ios/            iOS remote app (XcodeGen project) — created in M0
protocol/       shared test vectors for the link protocol — created in M0
relay/          the relay users run on their own server for Cloud mode (Go, standard library only; D-106)
docs/
  ARCHITECTURE.md   components, transports, background behavior
  PROTOCOL.md       pairing, crypto and message format (draft v0)
  PRIVACY.md        every data flow and permission; must match the code
  ROADMAP.md        milestones; the current one is marked
  DECISIONS.md      append-only decision log (D-001, D-002, …)
  RELEASING.md      how releases are built, signed and published
.github/        CI and release workflows, policy-check scripts
SECURITY.md     vulnerability reporting and release verification
LICENSE.md      FSL-1.1-ALv2
```

## Commands

**Android** (run in `android/`; JDK 17; the SDK path comes from `ANDROID_HOME` or `android/local.properties`):

- Build the debug APK: `./gradlew assembleDebug` (output in `app/build/outputs/apk/debug/`)
- Unit tests: `./gradlew test`
- Lint: `./gradlew lint`
- Everything CI runs: `./gradlew assembleDebug assembleRelease test lint`, then
  `../.github/scripts/android-policy-check.sh app/build/outputs/apk/release/app-release-unsigned.apk release`
  (fails on `INTERNET` permission, forbidden SDKs or a debuggable release)
- End to end on the emulator against the fake iPhone (debug builds only, D-018): install the debug APK, then
  `adb forward tcp:47800 tcp:47800`, read the pairing link with
  `adb shell content query --uri content://app.pairline.android.debug.devtools/pairing`, and run
  `python3 -I protocol/tools/fake_remote.py pair --pair-uri '<link>' status threads listen --seconds 30`.
  Inject events with `adb emu sms send 5551234 "Your code is 4821"` and `adb emu gsm call 5551234`.
  Details: `android/README.md`.

Release APKs are built only by GitHub Actions from an `android-v*` tag: `docs/RELEASING.md`.

**iOS** (run in `ios/`; Xcode 27.2, XcodeGen; the generated `Pairline.xcodeproj` isn't committed):

- Generate the project: `xcodegen generate`
- Build: `xcodebuild -scheme Pairline -destination 'generic/platform=iOS Simulator' build`
- Unit tests (protocol vectors, session, link, data, OTP, trial, StoreKit):
  `xcodebuild -scheme Pairline -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test`
  (any installed iPhone simulator from `xcrun simctl list devices available`)
- Everything CI runs: the tests, a Release build
  (`xcodebuild -scheme Pairline -configuration Release -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build`),
  then `../.github/scripts/ios-policy-check.sh <path>/Release-iphonesimulator/Pairline.app`
  (fails on any third-party SDK but the pinned RevenueCat, on RevenueCat set up to send more than D-111 allows, or on
  debug-only code in the Release binary). CI builds the tests ad-hoc signed
  (`CODE_SIGN_IDENTITY=-`) because the Keychain needs an entitlement. CI skips `StoreKitTests`: GitHub's runners (and a
  freshly created simulator) serve the StoreKit test products but never finish a purchase, so the tests hang. **Run
  them locally before every release**, on a simulator that has run the app before. GitHub's runners stop at Xcode
  26.6, so CI builds with it; code that needs Xcode 27's SDK goes inside `#if compiler(>=6.4)`
- Running from Xcode uses `Pairline/Store/Pairline.storekit`, so the trial and purchase work without Apple's servers.
- On a real iPhone (team 7Y68TERDUC in `project.yml`):
  `xcodebuild -scheme Pairline -destination 'id=<udid>' -allowProvisioningUpdates build`, then
  `xcrun devicectl device install app --device <udid> <derived data>/Build/Products/Debug-iphoneos/Pairline.app` and launch
  once with `xcrun devicectl device process launch --device <udid> app.pairline.ios -- -PairlineAccess purchased`
  (`xcrun devicectl list devices` shows the UDID). For a tester's iPhone reached remotely, where no launch argument can
  be passed, build with `SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) PAIRLINE_TESTER_UNLOCKED'` (starts as purchased;
  debug builds only); its log lines also go to the device's system log (`idevicesyslog -p Pairline` on the tester's
  Mac). Debug builds remember that override until `-PairlineAccess reset`,
  because outside Xcode's ⌘R (home screen, background relaunch) the StoreKit file doesn't apply and the App Store
  products don't exist until App Store Connect is set up.
- End to end on the Simulator against the fake bridge (no Android device needed), debug builds only (D-029):
  `python3 -I protocol/tools/fake_bridge.py --port 47810 --control-port 47811`, then
  `xcrun simctl launch booted app.pairline.ios -PairlineAccess purchased -PairlineTCPPort 47810 -PairlinePairLink "<printed link>"`,
  and inject events with `echo otp | nc 127.0.0.1 47811` (`help` lists commands). Use port 47800 (the default) to
  reach the Android emulator through `adb forward` instead.
- Your own server on the Simulator (D-106): run the relay on the Mac (Relay commands below), relaunch the paired app
  with `-PairlineFakeCloudMode -PairlineRelayLink "<relay link>"` (Cloud mode's settings without iCloud, and the server;
  debug builds only), then `echo "nearby off" | nc 127.0.0.1 47811`: the fake bridge waits at the relay and the app
  reaches it there. Details in `fake_bridge.py`'s docstring
- Translations: `xcodebuild -exportLocalizations -project Pairline.xcodeproj -localizationPath <dir> -exportLanguage fa -exportLanguage ar`,
  translate the XLIFF files, then `xcodebuild -importLocalizations -project Pairline.xcodeproj -localizationPath <file>.xliff` (D-028).
- App icon: `swift tools/make_icon.swift Pairline/Resources/Assets.xcassets`
- Accessibility (D-096): `tools/accessibility-audit.sh quick` after any UI change, the full `tools/accessibility-audit.sh`
  before every release. It checks Reduce Motion in the code, then runs Apple's accessibility audit on every screen it can
  open in demo mode (`PairlineAccessibilityTests`, its own `Accessibility` scheme, not run by CI) and lists what breaks
  the App Store's Larger Text and Sufficient Contrast labels. A new screen gets a line in
  `PairlineAccessibilityTests/AccessibilityAudit.swift`. Needs ImageMagick

**Relay** (run in `relay/`; Go 1.24 or later, standard library only, no `require` lines, D-106):

- Tests: `go vet ./... && go test -race ./...` (the shared vectors in `protocol/test-vectors/v1-remote.json` included)
- Run it on the Mac for the emulator and Simulator:
  `PAIRLINE_RELAY_LISTEN=:47840 PAIRLINE_RELAY_DATA=<scratch dir> PAIRLINE_RELAY_PUBLIC=127.0.0.1:47840 go run .`
  prints the link (debug builds of both apps accept local addresses; the emulator reaches the Mac at 10.0.2.2)
- QR codes, after changing `qr.go`: `QR_PNG_DIR=<dir> go test -run TestQRDecodes .` then
  `swift tools/qr-check.swift <dir>` (Apple's own detector must read every sample), and update `qrGolden`
- The image: `docker build -t pairline-relay .`. Releases come from a `relay-v*` tag (`relay-release.yml`).
  User guide: `relay/README.md`

**CI:** `.github/workflows/android.yml` runs on every push and pull request that touches `android/` or `protocol/`.
`.github/workflows/ios.yml` runs on pull requests that touch `ios/` or `protocol/`, and manually (D-022).
`.github/workflows/relay.yml` runs on every push and pull request that touches `relay/` or the test vectors.

## Development machine

- macOS with Xcode 27.2, JDK 17, Gradle and XcodeGen (Homebrew)
- Android SDK at `~/Library/Android/sdk` (platforms 33, 36 and 37.0; build-tools 33.0.1, 35.0.0, 36.0.0, 37.0.0;
  NDK 27.1.12297006 and CMake 3.22.1 for the Wireless debugging pairing code, D-054),
  with emulators `pairline-30` (Android 11) and `pairline-36` (Android 16). Both can test Talk on iPhone's helper:
  turn on Wireless debugging in their Developer options (the network prompt may need Tab/Enter instead of a tap):
  `~/Library/Android/sdk/emulator/emulator -avd pairline-36`
- iOS Simulator "iPhone 18 Pro" (iOS 27). Full two-app test: run the Android debug build on the emulator,
  `adb forward tcp:47800 tcp:47800`, read the pairing link from the devtools provider (see Commands), then
  `xcrun simctl launch booted app.pairline.ios -PairlineAccess purchased -PairlinePairLink "<link>"`
- Bluetooth, real carrier SMS/calls and CallKit need **real devices**. Everything above the transport can be
  tested on the Android emulator and the iOS Simulator through the debug-only TCP link (D-018):
  `adb forward tcp:47800 tcp:47800`, then fake SMS and calls with `adb emu sms send <number> <text>` and
  `adb emu gsm call <number>`.

## Working agreements

- Start each session by reading the current milestone in `docs/ROADMAP.md`; tick its checklist as
  work lands.
- Record decisions in `docs/DECISIONS.md` (append-only, dated). Don't silently reverse one; add a
  new entry that supersedes it.
- Both apps implement `docs/PROTOCOL.md`; shared test vectors in `protocol/` must pass on both.
- User-visible strings in English, Persian, Arabic and Turkish from the start (D-019, D-033). Persian and Arabic are
  right-to-left; check every screen mirrored, with phone numbers and codes kept left-to-right. The App Store listing
  is English, Arabic and Turkish, and the iPhone app doesn't list its languages on its own screens (D-033).
- The iPhone app's App Store page promises Larger Text, Sufficient Contrast (through Increase Contrast), Reduced
  Motion, Dark Interface and Differentiate Without Color (D-091), so new UI keeps them true: text styles or
  `@ScaledMetric`, no cut-off text at the accessibility sizes (`AdaptiveStack`), `.slide(from:reduceMotion:)` instead of
  `.move`, `brandGreenFill`/`brandRedFill`/`brandFill` behind white text, `Color(.secondaryLabel)` on materials, and
  never color alone for meaning. Rules and evidence: `docs/app-store/accessibility.md`.
- Persian text uses the bundled Estedad typeface (D-032). On iOS use text styles (`.font(.headline)`) or
  `.font(.rounded(_:weight:))`, not `.system(...)`, for anything that shows words; on Android use
  `MaterialTheme.typography`. Both switch to Estedad in Persian automatically.
- Small, reviewable commits. Never commit secrets, signing keys, keystores, `.env` files or
  provisioning profiles.
- **Commit and push as you go.** After each finished, building piece of work, commit it and push to
  `origin` (`github.com/mirzaaghazadeh/pairline`, private until D-014's conditions are met). Don't
  hold a long session's work back for one big commit at the end. Check that the build and tests pass
  before each push; CI (`.github/workflows/`) runs on every push to `main`.
- The website and its backend (`getpairline.com`, formerly `pairline.navid.tr`) live in a separate private repo, `pairline-web`,
  never in this one. The apps never call it (rule 2).

## Open items before the first public release

- Domain, final package IDs and bundle ID (D-007).
- Security contact address in `SECURITY.md`.
