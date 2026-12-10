# Queue System: handover

Version **1.0.0 (build 1)** · Flutter 3.35.3 · Dart 3.9.2 · Android 7.0+ (API 24) · iOS 13+

Queue System shows people their place in a queue (ticket, position,
estimated wait) and keeps working with a poor connection or none. This
document explains how the app is built, how to build, test and release it,
and the performance it achieves.

## Contents

1. [Demo](#1-demo)
2. [Architecture](#2-architecture)
3. [Set up](#3-set-up)
4. [Test](#4-test)
5. [Build the release](#5-build-the-release)
6. [Deploy](#6-deploy)
7. [Performance](#7-performance)
8. [Security](#8-security)
9. [Connecting a real backend](#9-connecting-a-real-backend)
10. [Known limitations](#10-known-limitations)

## 1. Demo

[`docs/demo.mp4`](demo.mp4): 2 minutes, recorded on an Android emulator
limited to 1 GB of RAM, using the signed release build on the simulated 2G
network (5 KB/s, 0.6–1.5 s delay, 15% of requests fail or hang).

| Time | What happens |
|---|---|
| 0:02 | First launch: a placeholder screen while the queue downloads (2.7 KB). |
| 0:13 | Take a ticket. It shows at once as `A-…`, 42nd in line, marked "Waiting to sync". |
| 0:16 | The request hangs, as 5% do on this network. The app stays usable; after the 30 s timeout it tries again. |
| 0:35 | Network panel: size of the last sync. Offline mode on. |
| 0:45 | The queue moves on the server; the phone shows its saved data. |
| 0:53 | Offline mode off: the ticket gets its number (A-168) and the position updates. |
| 1:03 | No signal: "Weak connection, trying again", saved data still shown. |
| 1:17 | Back on 2G: up to date again. |
| 1:28 | Live queue: the position counts down every few seconds. |

## 2. Architecture

The phone's own database is the source of truth for the screen. The network
only ever updates that database, so the app works the same online and
offline.

```
 ┌──────────────── Flutter UI ────────────────┐
 │ QueueDashboardScreen, widgets              │  shows DashboardState
 │ DashboardController (ChangeNotifier)       │  re-reads on every change
 └───────────────▲────────────────────────────┘
                 │ repository.changes (one event per saved write)
 ┌───────────────┴────────────────────────────┐
 │ QueueRepository  ─  SqliteQueueRepository  │  SQLite: tickets, offices,
 │ TicketCipher (encrypted id, tamper seal)   │  positions, sync state
 └───────────────▲────────────────────────────┘
                 │ applyServerChanges / takeChangesToSend
 ┌───────────────┴────────────────────────────┐
 │ QueueSyncService                           │  sends local changes, then
 │ QueueApi  ─  ApiClient  ─  NetworkMonitor  │  downloads what changed
 └───────────────▲────────────────────────────┘
                 │ HTTP + JSON (gzip) on 127.0.0.1
 ┌───────────────┴────────────────────────────┐
 │ MockQueueServer (own isolate)              │  stands in for the backend
 └────────────────────────────────────────────┘
```

| Part | Files | Responsibility |
|---|---|---|
| Startup | `lib/main.dart`, `lib/app_services.dart` | Shows the first screen at once, then opens the database, loads the device key and starts the mock server in parallel. |
| Domain | `lib/features/queue/domain/` | `Ticket`, `OfficeStatus`, `QueuePosition`, the `QueueRepository` interface. Plain Dart. |
| Storage | `lib/core/database/`, `lib/features/queue/data/sqlite_queue_repository.dart` | SQLite schema (version 3) and migrations; queue rules enforced by the database. |
| Network | `lib/core/network/` | `ApiClient`: timeouts, retries with backoff, gzip, payload logging. `NetworkMonitor`: Offline mode and reachability. |
| Sync | `lib/features/queue/data/sync/` | Optimistic updates: a change is saved locally first, sent in the background, and undone with a message if the server refuses it. |
| Mock backend | `lib/features/queue/data/remote/` | The JSON API, simulated networks (Wi-Fi, 3G, 2G, no signal), shared wire format. |
| Security | `lib/core/security/`, `DeviceKey.kt`, `AppDelegate.swift` | Ticket ID encryption and tamper detection; device key in the Android Keystore or iOS Keychain. |
| UI | `lib/features/queue/presentation/` | Dashboard, sync banner, network panel, demo controls. |

**Key decisions**

- **SQLite (sqflite)** for storage: positions are fast indexed counts, and
  the database itself enforces the queue rules. Alternatives are compared in
  [`storage-tradeoffs.md`](storage-tradeoffs.md).
- **No state-management package.** Flutter's own `ChangeNotifier` and the
  repository's change stream are enough, and leave less to keep up to date.
- **One sync = two requests at most:** all unsent changes in one `POST`,
  then one `GET` of what changed since the last sync. After the first
  download, a sync is a few hundred bytes.
- **Every change can be retried safely.** Each ticket carries its own id,
  and the server answers a repeated change with the same result.

## 3. Set up

Needs Flutter 3.35 (Dart 3.9); Android Studio with an Android SDK, and Xcode
for iOS.

```bash
flutter pub get
flutter run                  # debug build on a connected phone or emulator
```

The app starts its own mock server, so nothing else needs to run. To try the
API on its own:

```bash
dart run tool/mock_server.dart --port 8080 --profile 2g
curl -s --compressed 'http://127.0.0.1:8080/v1/sync?since=0'
```

## 4. Test

```bash
flutter analyze              # no issues
flutter test                 # 96 tests, about 15 s
```

| Tests | Cover |
|---|---|
| `sqlite_queue_repository_test`, `entities_test`, `sample_data_generator_test` | Storage, queue rules, positions, migrations |
| `dashboard_controller_test`, `queue_dashboard_screen_test` | The screen follows storage; loading, empty and error states |
| `api_client_test`, `network_monitor_test`, `mock_queue_server_test` | Timeouts, retries, backoff, Offline mode, simulated networks |
| `queue_sync_service_test`, `sync_edge_cases_test` | Optimistic updates, undo, lost answers, server restarts, 2G |
| `ticket_security_test` | Encryption, edited tickets put right, upgrading older data |
| `mock_server_host_test` | The mock server stops with the app (memory leak) |
| `sync_payload_test` | Prints the size of standard syncs on Wi-Fi and 2G |

Every widget test also fails on memory leaks (Flutter's leak tracker, set up
in `test/flutter_test_config.dart`).

**Low-RAM device check.** The figures in section 7 come from an Android
emulator with 1 GB of RAM:

```bash
avdmanager create avd -n LowRam_1GB -k "system-images;android-36;google_apis;x86_64" -d "Nexus 5"
emulator -avd LowRam_1GB -cores 2 -no-snapshot -qemu -append "mem=1024M"
adb shell cat /proc/meminfo | head -1      # MemTotal: about 988 MB
```

Android 16 images refuse to start with less than 2 GB, so `mem=1024M` limits
the kernel instead. Disable the bundled Google apps (`adb shell pm
disable-user --user 0 <package>`) to get close to an Android Go phone.

## 5. Build the release

```bash
tool/release.sh              # add --no-ios when not on a Mac
```

It checks formatting, analyzes, runs all tests, then builds into
`dist/<version>/`:

| File | Use |
|---|---|
| `queue_system-1.0.0+1.aab` | Upload to Google Play |
| `queue_system-1.0.0+1-arm64-v8a.apk` | Direct install on most phones |
| `queue_system-1.0.0+1-armeabi-v7a.apk` | Older 32-bit phones |
| `queue_system-1.0.0+1-x86_64.apk` | Emulators |
| `SHA256SUMS` | Checksums |
| `symbols/` | Debug symbols. Keep them: the code is obfuscated, and crash reports can only be read with these (see section 6). |

iOS is built unsigned (`build/ios/iphoneos/Runner.app`); sign it in Xcode.

**Signing (Android).** Release builds are signed with the upload key named
in `android/key.properties`:

```properties
storePassword=…
keyPassword=…
keyAlias=upload
storeFile=/absolute/path/to/upload-keystore.jks
```

The key and this file are **never committed** (both are in `.gitignore`).
Without the file, release builds fall back to the debug key, which is fine
for testing but which Google Play rejects. To create a new upload key:

```bash
keytool -genkeypair -v -keystore ~/upload-keystore.jks -storetype PKCS12 \
  -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

Keep the keystore and its password backed up somewhere safe. Losing them
means asking Google to reset the upload key.

Check a build's signature:

```bash
apksigner verify --print-certs dist/1.0.0+1/queue_system-1.0.0+1-arm64-v8a.apk
```

## 6. Deploy

**Version.** Raise `version:` in `pubspec.yaml` before every release:
`1.0.1+2` means version name 1.0.1, build number 2. The build number must
always go up.

**Google Play**

1. Create the app in the Play Console, with package name
   `com.umair.queue_system`.
2. Use Play App Signing: Google keeps the key users' phones see, and the
   key the first bundle is signed with becomes the upload key.
3. Upload the `.aab` to the internal testing track first, then promote it.
4. Keep `dist/<version>/symbols/` for every released version. The Dart code
   is obfuscated, so turn a crash's stack trace back into file names and
   lines with
   `flutter symbolize -i crash.txt -d symbols/app.android-arm64.symbols`.

**Direct install (testers):** `adb install queue_system-1.0.0+1-arm64-v8a.apk`.

**App Store**

1. Open `ios/Runner.xcworkspace` in Xcode, choose a development team under
   Signing & Capabilities (bundle id `com.umair.queueSystem`).
2. Product › Archive, then upload to App Store Connect and test with
   TestFlight.

## 7. Performance

All figures are from release builds on the 1 GB Android emulator (section 4)
unless stated otherwise.

**Start and memory**

| Measure | Before optimizing | Final release |
|---|---|---|
| Cold start to first frame, median of 10 | 2.05 s | 0.94 s |
| Memory after reopening the app 15 times | 252 MB | 67 MB |
| Memory when idle | 96 MB | 79–94 MB |
| Mock servers running after 15 reopenings | 16 | 1 |
| App size, arm64 APK | 16.2 MB | 15.4 MB |

An empty Flutter app uses 79 MB and starts in about 2 s with the default
renderer on this emulator, so most of the remaining memory and time is
Flutter itself. Idle memory varies with how much the system has swapped out.

What made the difference:

- **Leak fixed.** When Android closed the screen to free memory, the mock
  server kept running, and each reopening started another one.
- **Skia renderer on Android.** Impeller took about a second longer to draw
  the first frame on this device.
- **First frame first.** The screen no longer waits for the database, key and
  server; they start in parallel behind it.
- **Smaller build.** Unused `cupertino_icons` removed; obfuscated build with
  debug symbols kept separately.

**Network (2G profile: 5 KB/s, 0.6–1.5 s delay, no random failures)**

| Sync | Sent | Received (gzip) | JSON before gzip | Time |
|---|---|---|---|---|
| First sync, 217 tickets | 0 B | 2.7 KB | 27.0 KB | 1.6 s |
| Next customer served | 0 B | 277 B | 664 B | 1.1 s |
| Take a ticket (send + download) | 104 B | 379 B | 574 B | 2.1 s |

Message bodies only; HTTP headers add about 200 bytes per response. Re-run
with `flutter test test/features/queue/sync_payload_test.dart`.

**Resilience**

| Setting | Value |
|---|---|
| Time to connect | 10 s |
| Time for a whole request | 30 s |
| Attempts per request | 4, waiting about 1, 2, then 4 s (or as the server asks) |
| Retried | No connection, timeout, server errors (5xx), rate limiting (429) |
| Automatic sync | Every 20 s; after failures, waits longer each time, up to 2 min |

## 8. Security

- **Ticket ID encrypted** with AES-256-GCM. Whoever knows a ticket's id can
  cancel it, so it is never stored readable.
- **Tamper seal** (HMAC-SHA256) on each of the user's tickets. If the stored
  ticket is edited (number, status, owner), the app stops trusting it and
  asks the server for the real one.
- **Device key** stays on the phone: wrapped by the Android Keystore, or kept
  in the iOS Keychain ("this device only"). Android backups are turned off,
  so copying the data to another phone gives nothing usable.
- Deleted rows are overwritten (`PRAGMA secure_delete`).
- Plain HTTP is allowed only to the local mock server (Android network
  security config, iOS local networking).

## 9. Connecting a real backend

The mock server implements the API the app expects (`GET /v1/sync`,
`POST /v1/changes`, `GET /v1/health`), described at the top of
`mock_queue_server.dart`; the JSON shape is in `wire_format.dart`. To switch:

1. Give `ApiClient` the real HTTPS address in `lib/app_services.dart` and
   stop starting `MockServerHost`.
2. Remove the demo controls (`DemoController`, the simulated network
   buttons in `network_sheet.dart`).
3. Remove the plain-HTTP exceptions for `127.0.0.1`
   (`android/app/src/main/res/xml/network_security_config.xml`, `NSAppTransportSecurity` in
   `ios/Runner/Info.plist`).
4. Add authentication: today any client that knows a ticket id can cancel it.

## 10. Known limitations

- **The backend is a mock.** It runs inside the app and its data resets when
  the app restarts; a waiting ticket is then sent again and gets a new number
  at the end of the line.
- **Not tested on physical phones.** Figures come from the emulator, whose
  graphics are software-rendered. The Skia renderer choice should be
  re-checked on real low-end phones, and Flutter may remove that option
  later (delete one line in `AndroidManifest.xml` to go back to Impeller).
- **A request that hangs costs up to 30 s** before it is retried (seen in
  the demo at 0:16). The app stays usable meanwhile; a timeout based on
  progress rather than total time would shorten this.
- **Only the user's own tickets are sealed.** Other people's tickets and
  office data on the phone are not; the next full sync replaces them.
- **iOS is built but not signed**: a development team must be set in Xcode.
