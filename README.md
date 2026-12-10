# Queue System

An offline-first Flutter app that shows people their place in a queue (ticket,
position, estimated wait) and keeps working on a 2G connection or with none.

- **Handover:** how to build, test and release, architecture and performance:
  [`docs/HANDOVER.md`](docs/HANDOVER.md)
- **Demo:** [`docs/demo.mp4`](docs/demo.mp4) (2 min, low-RAM device on simulated 2G)

<img src="docs/screenshot.jpg" alt="Dashboard: ticket A-168 at Main Branch, 37th in line, about 54 minutes, up to date on 2G" width="320">

```bash
flutter pub get && flutter run     # try it
flutter test                       # 96 tests
tool/release.sh                    # release build into dist/
```

The sections below go into detail on each part.

## Contents

- [Low-end devices and security](#low-end-devices-and-security)
- [Network layer](#network-layer)
- [Queue dashboard](#queue-dashboard)
- [What's here](#whats-here)
- [Run it](#run-it)
- [Entities](#entities)
- [Database schema](#database-schema)
- [How it works offline](#how-it-works-offline)
- [Repository](#repository)
- [Sample data: 1000 rows](#sample-data-1000-rows)
- [Storage trade-offs](#storage-trade-offs)
- [Tests](#tests)
- [Fixes](#fixes)

## Low-end devices and security

Measured on an Android 16 emulator limited to 1 GB of RAM and 2 CPU cores,
with release builds.

| | Before | After |
|---|---|---|
| Cold start to first frame (median of 10) | 2.05 s | 0.94 s |
| Memory after reopening the app 15 times | 252 MB | 67 MB |
| Memory when idle | 96 MB | 79–94 MB |
| APK (arm64) | 16.2 MB | 15.4 MB |

An empty Flutter app uses 79 MB on the same emulator.

- **Memory leak fixed.** When Android closed the screen to free memory, the
  mock server kept running, and each reopening added another one. It now
  stops with the screen. Widget tests also fail on leaks
  ([`flutter_test_config.dart`](test/flutter_test_config.dart)).
- **Faster start.** The first frame no longer waits for the database and
  server. Most of the gain comes from using Flutter's Skia renderer instead of
  Impeller on Android (one setting in `AndroidManifest.xml`). The emulator
  draws in software, so check this on a real phone too.
- **Smaller app.** Removed the unused `cupertino_icons` and stripped debug
  symbols from the release build.

### Local data protection

- **Encrypted ticket ID.** The user's ticket ID is stored with AES-256-GCM
  ([`ticket_cipher.dart`](lib/core/security/ticket_cipher.dart)). The key is
  protected by the Android Keystore or the iOS Keychain.
- **Tamper check.** Each of the user's tickets has an HMAC-SHA256 seal. If
  someone edits the row, the app stops trusting it and gets the real ticket
  from the server.
- **Limits.** Other people's tickets and office data are not sealed; a full
  sync replaces them. Someone in full control of the phone while the app is
  running can still get around this.

### Build the small release

```bash
flutter build apk --release --split-per-abi --obfuscate --split-debug-info=build/symbols
```

## Network layer

The app syncs with a local mock server over real HTTP and stays usable on a
2G connection: every action is saved on the phone first, and the network
catches up in the background.

| Requirement | Where |
|---|---|
| Mock API client and local JSON server | [`api_client.dart`](lib/core/network/api_client.dart), [`queue_api.dart`](lib/features/queue/data/remote/queue_api.dart), [`mock_queue_server.dart`](lib/features/queue/data/remote/mock_queue_server.dart) |
| Timeouts, and retries with exponential backoff | `NetworkTimeouts` and `RetryPolicy` in [`api_client.dart`](lib/core/network/api_client.dart) |
| Online/offline toggle | [`network_monitor.dart`](lib/core/network/network_monitor.dart), [`network_sheet.dart`](lib/features/queue/presentation/widgets/network_sheet.dart) |
| Optimistic updates | [`queue_sync_service.dart`](lib/features/queue/data/sync/queue_sync_service.dart) |
| Payload size measured and logged | `SyncPayload`, [`sync_payload_test.dart`](test/features/queue/sync_payload_test.dart) |

- **Timeouts:** 10 s to connect, 30 s for a whole attempt.
- **Retries:** up to 4 attempts, waiting about 1, 2, then 4 s (half of each
  wait is random), or longer if the server sends `Retry-After`. Only failures
  that may pass are retried: no connection, timeout, 5xx, 429.
- **Optimistic updates:** a ticket shows at once as `A-…` and gets its number
  when the server accepts it. If the server refuses, the change is undone and
  the user is told why.
- **Small syncs:** after the first download, only changes are sent, gzipped.

### Payload of a standard sync

Measured by `flutter test test/features/queue/sync_payload_test.dart`, with
1000 tickets on the server and no random faults. Sizes are message bodies;
HTTP headers add roughly 200 bytes per response.

| Sync | Sent | Received (gzip) | Before gzip | Time on 2G |
|---|---|---|---|---|
| First sync (217 tickets) | 0 B | 2.7 KB | 27.0 KB | 1.6 s |
| Next customer served | 0 B | 277 B | 664 B | 1.1 s |
| Take a ticket | 104 B | 382 B | 574 B | 2.1 s |

The app logs the same figures after each sync (`queue.sync` in DevTools) and
shows the last one in the network panel.

### Run the server on its own

```bash
dart run tool/mock_server.dart --port 8080 --profile 2g
curl -s --compressed 'http://127.0.0.1:8080/v1/sync?since=0'
```

The mock server keeps its data in memory, so it starts fresh with the app. A
ticket the user was waiting with is sent again and gets a new number at the
end of the line.

## Queue dashboard

The main screen shows the user's place in line. It updates the moment local
storage changes, has proper loading and empty states, and stays smooth while
data is being prepared.

| Requirement | Where |
|---|---|
| Main dashboard screen | [`queue_dashboard_screen.dart`](lib/features/queue/presentation/queue_dashboard_screen.dart) |
| State management that observes database changes | [`dashboard_controller.dart`](lib/features/queue/presentation/dashboard_controller.dart), [`dashboard_state.dart`](lib/features/queue/presentation/dashboard_state.dart), `QueueRepository.changes` |
| Custom widgets for Queue Position and Wait Time | [`queue_position_card.dart`](lib/features/queue/presentation/widgets/queue_position_card.dart), [`wait_time_card.dart`](lib/features/queue/presentation/widgets/wait_time_card.dart) |
| UI stays responsive during data processing | Background isolate + batched writes, see below |

### How the screen stays in step with storage

```
 any write ──▶ SQLite ──▶ repository.changes ──▶ DashboardController ──▶ screen
 (user or sync)         (one event per          (re-reads, builds one   (rebuilds only
                         committed write)         DashboardState)          if it changed)
```

- **The database announces its own changes.** sqflite can't watch queries,
  so `SqliteQueueRepository` emits on `changes` after every write commits.
  Each action is one transaction with one event, so the screen never sees a
  half-finished change, such as a new ticket before its position is set.
- **The controller re-reads and publishes one state.** `DashboardController`
  (a Flutter `ChangeNotifier`, so no extra package) listens, reads the
  user's ticket, position and offices, and exposes one of four states:
  `Loading`, `Empty`, `Ready` or `Error`. A burst of writes causes at most
  one read in progress plus one after it, not one read per write. A read
  that finds nothing new causes no rebuild.
- **Actions only write.** "Take a ticket" and "Cancel" write to storage and
  return. The new state comes back through the same change stream, so the
  screen can't disagree with what is saved.
- **Time passing counts as a change.** Every 30 seconds the controller
  re-reads, so "may be out of date" appears on time even when nothing is
  written.

### States

| State | What the user sees |
|---|---|
| Loading | A pulsing outline of the dashboard and "Preparing your offline queue…" (first launch waits for the first sync). |
| Empty, offices saved | "You're not in a queue" and **Take a ticket**: pick an open office and service. |
| Empty, nothing saved | "No office data yet. Connect once…". |
| Ready, waiting | The Queue Position and Wait Time cards, side by side on wide screens. |
| Ready, called | The card turns highlighted: "It's your turn. Please go to counter 3". |
| Ready, being served | "Being served at counter 3". |
| Error | The message and **Try again**. |

A ticket taken offline shows `A-…` and a **Waiting to sync** chip until the
server assigns its number.

### The two custom widgets

- **`QueuePositionCard`:** ticket code, office and service, the position as
  a large number that slides to its new value when it changes, people ahead
  ("You're next" at 1), and who is being served now. It changes to "go to
  counter N" when called. It has a screen-reader label ("Position 21 in
  line, 20 people ahead").
- **`WaitTimeCard`:** estimated wait ("~30 min"), the clock time to expect
  ("Expected around 13:00"), the sum behind it ("20 ahead × 6 min ÷ 4
  counters") and how fresh the data is, in red with "may be out of date"
  when it is over 5 minutes old.

### Staying responsive

- **Stored data first.** After the first launch the dashboard shows what is
  saved on the phone straight away and syncs in the background.
- **Heavy work off the UI thread.** The mock server runs on its own isolate,
  and large responses are unzipped and parsed on a background isolate.
- **Fewer trips to the database.** Saves are batched: 1000 tickets are two
  database calls instead of 2000, inside one transaction. The sample-data
  script went from about 1170 ms to 815 ms.
- **Small reads, few rebuilds.** The dashboard reads one ticket, one
  position and the offices (a few milliseconds), and only rebuilds when the
  result differs.

### Try it

`flutter run`, then use the buttons in the app bar:

- **Network (2G):** switch Offline mode on or off, simulate Wi-Fi, 3G, 2G or
  no signal, and see the size of the last sync.
- **Next customer:** the line moves by one on the server, then the app syncs.
- **Play/pause:** the line moves every 5 seconds.

## What's here

| Requirement | Where |
|---|---|
| Entity structure for Ticket and OfficeStatus | [`lib/features/queue/domain/entities/`](lib/features/queue/domain/entities/) |
| Local repository pattern | [`queue_repository.dart`](lib/features/queue/domain/queue_repository.dart) (interface), [`sqlite_queue_repository.dart`](lib/features/queue/data/sqlite_queue_repository.dart) (SQLite) |
| Script that generates 1000 rows of queue data | [`tool/generate_sample_data.dart`](tool/generate_sample_data.dart), output in [`sample_data/`](sample_data/) |
| Trade-offs of the storage library | [`docs/storage-tradeoffs.md`](docs/storage-tradeoffs.md) |

```
lib/
├── main.dart                         Shows the first screen at once
├── app_services.dart                 Starts storage, mock server and sync
├── core/
│   ├── database/queue_database.dart  Schema, indexes, migrations
│   ├── network/                      API client, network monitor
│   └── security/                     Ticket encryption, device key
└── features/queue/
    ├── domain/                       Plain Dart, no Flutter or database code
    │   ├── entities/                 Ticket, OfficeStatus, QueuePosition, enums
    │   └── queue_repository.dart     The repository interface
    ├── data/
    │   ├── sqlite_queue_repository.dart
    │   ├── row_mappers.dart          Entity <-> database row
    │   ├── sample_data_generator.dart
    │   ├── remote/                   Mock server, its API and JSON format
    │   └── sync/                     Background sync
    └── presentation/
        ├── queue_dashboard_screen.dart   The main screen
        ├── dashboard_controller.dart     Watches storage, publishes state
        ├── dashboard_state.dart          Loading / Empty / Ready / Error
        ├── demo_controller.dart          Demo buttons
        └── widgets/
            ├── queue_position_card.dart  Queue Position widget
            ├── wait_time_card.dart       Wait Time widget
            ├── dashboard_skeleton.dart   Loading state
            ├── empty_queue_view.dart     Empty state + take a ticket
            ├── office_status_tile.dart
            ├── network_sheet.dart        Network panel
            ├── sync_status_banner.dart
            └── format.dart
tool/generate_sample_data.dart        1000-row generator script
tool/mock_server.dart                 The mock server on its own
sample_data/                          Generated queue_sample.db and .json
docs/storage-tradeoffs.md
```

## Run it

Requires Flutter 3.35 (Dart 3.9).

```bash
flutter pub get
flutter run                                    # the app (iOS or Android)
flutter test                                   # 96 tests
dart run tool/generate_sample_data.dart        # regenerate sample_data/
```

On first launch the app shows its loading state until the first sync has
downloaded the queue from the mock server. After that everything on screen is
read from local storage.

## Entities

### `Ticket` — [ticket.dart](lib/features/queue/domain/entities/ticket.dart)

The user's own ticket, or another customer's ticket in the office's queue.

| Field | Type | Meaning |
|---|---|---|
| `id` | String | Unique id. Tickets created offline get a device-made id (`local-…`) so they never clash with server ids. |
| `officeId` | String | The office. |
| `serviceCode` | String | Service line, e.g. `A` general, `B` payments, `C` documents. |
| `number` | int? | Number in the day's line for that service. `null` while an offline ticket waits for the server to assign one. |
| `serviceDate` | String | `yyyy-MM-dd`. Numbers restart each day. |
| `status` | TicketStatus | `waiting`, `called`, `serving`, `completed`, `cancelled`, `noShow`. |
| `issuedAt`, `calledAt`, `completedAt` | DateTime | Life-cycle times. |
| `counter` | int? | Counter the ticket was called to. |
| `position` | int? | Place in line, 1 = next. Only set while waiting. |
| `positionUpdatedAt` | DateTime? | When `position` was last worked out. |
| `isMine` | bool | This device's user owns the ticket. |
| `syncState` | SyncState | `synced`, `pendingCreate` (made offline), `pendingCancel` (cancelled offline). |
| `updatedAt` | DateTime | Last change. |

`code` gives the label people see: `A-042`, or `A-…` before a number exists.

### `OfficeStatus` — [office_status.dart](lib/features/queue/domain/entities/office_status.dart)

The latest known state of an office.

| Field | Type | Meaning |
|---|---|---|
| `officeId`, `name` | String | |
| `isOpen` | bool | Serving customers now. |
| `opensAt`, `closesAt` | String | `HH:mm`. |
| `nowServing` | String? | Ticket code at the counter most recently, e.g. `A-126`. |
| `waitingCount` | int | Tickets waiting across all services. |
| `countersOpen` | int | Counters serving now. |
| `averageServiceMinutes` | int | Used for wait estimates. |
| `updatedAt` | DateTime | When the office produced this status. |
| `syncedAt` | DateTime | When this device saved it. |

### `QueuePosition` — [queue_position.dart](lib/features/queue/domain/entities/queue_position.dart)

Not stored; built by the repository from a ticket and its office.

| Member | Meaning |
|---|---|
| `position`, `peopleAhead` | Place in line and people in front. |
| `estimatedWait` | `peopleAhead × averageServiceMinutes ÷ countersOpen`, rounded up. |
| `asOf` | How fresh the position is: when it was worked out, or when the office's data was last synced (`syncedAt`), whichever is older. |
| `isStale(now)` | Older than 5 minutes: the app says "may be out of date". |

## Database schema

SQLite, version 3, defined in
[`queue_database.dart`](lib/core/database/queue_database.dart).

```
office_status (1) ───< tickets (many)
  office_id PK            id PK
  name                    office_id FK → office_status
  is_open                 service_code, number, service_date
  opens_at, closes_at     status, issued_at, called_at, completed_at, counter
  now_serving             position, position_updated_at
  waiting_count           is_mine, sync_state, updated_at
  counters_open
  average_service_minutes
  updated_at, synced_at
```

| Index / rule | Purpose |
|---|---|
| `idx_tickets_line (office_id, service_date, service_code, status, number)` | Line order and fast position counting. |
| `idx_tickets_number` unique `(office_id, service_date, service_code, number)` where number is set | A number is used once per line and day. |
| `idx_tickets_one_active_mine` unique `(office_id)` where mine and active | The user holds at most one active ticket per office. |
| `idx_tickets_mine`, `idx_tickets_pending` | Quick lookups of "my tickets" and unsynced changes. |
| CHECK on `status`, `sync_state`, `is_open`, `is_mine` | Only known values can be stored. |
| Foreign key `tickets.office_id` | Tickets always belong to a known office. |
| `tickets.seal` | Tamper seal on the user's own tickets. |
| `sync_meta` table (key, value) | Sync bookkeeping, such as how far this phone has read the server's changes. |

To change the schema, raise `QueueDatabase.version` and add that version's
SQL steps; existing installs run only the new steps.

## How it works offline

- **Everything is read locally.** The screen and any business logic read
  through the repository from the phone's database; nothing needs a
  connection.
- **Queue position.** When ticket data arrives (sync, or the sample data),
  `recomputePositions` sets each waiting ticket's position: 1 + waiting
  tickets in the same office, day and service with a lower number.
  Finished tickets lose their position. The user's position is then a
  single-row read.
- **How fresh is it.** Every position keeps `positionUpdatedAt`, and every
  office status keeps `updatedAt` and `syncedAt`. A position recalculated
  on the phone is only as fresh as the data it was counted from, so "as of"
  is the older of `positionUpdatedAt` and the office's `syncedAt`. The app
  shows "as of 12:30" and warns when that is over 5 minutes old, instead of
  pretending it's live.
- **Actions while offline.**
  - *Take a ticket:* saved as `pendingCreate`, with no number (`A-…`) and an
    estimated position at the end of the line. The server assigns the real
    number later (`markSynced(id, assignedNumber: 42)`).
  - *Cancel:* a synced ticket becomes `cancelled` + `pendingCancel`, and
    everyone behind moves up. A ticket that was never sent is just deleted.
- **Sync outbox.** `getPendingChanges()` lists what to send when the
  connection returns; `markSynced()` clears each item. If the server's
  number is already used in that line, `markSynced()` throws a
  `QueueException` and leaves the ticket pending. The background sync uses
  `takeChangesToSend()` and `applyServerChanges()`; see
  [Network layer](#network-layer).

## Repository

[`QueueRepository`](lib/features/queue/domain/queue_repository.dart) is the
only way the app reaches stored data; screens never see SQL. The screen test
swaps in a small fake repository with no database, which is the point of the
pattern.

| Method | Does |
|---|---|
| `changes` | Stream that emits once after every committed write. The dashboard listens to it. |
| `saveQueueUpdate(tickets:, offices:, now:)` | Saves a whole update (offices, tickets, recalculated positions) in one transaction, with one change event. |
| `dispose()` | Closes `changes`. |
| `getOffices()`, `getOfficeStatus(id)` | Read office status. |
| `saveOfficeStatuses(list)` | Insert or update statuses (e.g. after sync). |
| `saveTickets(list)` | Insert or update tickets in one transaction, in two batches. Throws `QueueException` if a rule would break. |
| `getTicket(id)`, `getQueue(officeId, date, statuses:)` | Read tickets, in line order. |
| `getMyTickets(activeOnly:)` | The user's tickets, newest first. |
| `getMyPosition(ticketId)` | `QueuePosition` for a waiting ticket. |
| `recomputePositions(officeId, date, now:)` | Recalculate positions from local data. |
| `requestTicketOffline(...)`, `cancelMyTicket(...)` | Offline actions. |
| `getPendingChanges()`, `markSynced(id, assignedNumber:)` | Sync outbox. `markSynced` throws `QueueException` for an unknown ticket or a number already in use. |
| `checkTickets(now:)` | Finds the user's tickets that were edited outside the app. |
| `takeChangesToSend()`, `applyServerChanges(...)`, `rollbackPendingChange(...)` | Used by the background sync: send, merge the server's data, undo a refused change. |
| `readMeta(key)`, `writeMeta(key, value)` | Sync bookkeeping. |
| `countTickets()` | Row count. |

Implemented by
[`SqliteQueueRepository`](lib/features/queue/data/sqlite_queue_repository.dart).
It uses only `sqflite_common`, so the same code runs in the app (sqflite) and
in plain Dart (`sqflite_common_ffi`) for the script and tests.

## Sample data: 1000 rows

```bash
dart run tool/generate_sample_data.dart [--count 1000] [--seed 42] [--date 2026-11-21] [--out sample_data]
```

Generates one day of queue data as seen at 12:30 and writes:

- `sample_data/queue_sample.db` — a ready SQLite database (same schema as the
  app), written through the real repository.
- `sample_data/queue_sample.json` — the same rows as JSON.

The checked-in sample (seed 42):

```
Generated 1000 tickets for 4 offices (seed 42, 2026-11-21 12:30)
  waiting: 201, called: 7, serving: 9, completed: 701, cancelled: 42, no_show: 40
  offices: Airport Office (closed, 0 waiting); City Centre (open, 71 waiting);
           Main Branch (open, 84 waiting); North Branch (open, 46 waiting)
  my ticket: A-147 at Main Branch, position 21, 20 ahead, ~30 min
```

The data is realistic and self-consistent: tickets issued from 09:00, earlier
tickets finished, one serving and maybe one called per line, the newest
waiting, a closed office with everyone served, and exactly one active ticket
belonging to the user. The same seed always produces the same data. Checks
run on the generated file found no gaps in any line's positions, no finished
ticket with a position, no duplicate numbers, and office waiting counts that
match the tickets.

From code, `generateSampleQueueData(now: ...)` accepts any time after 09:00
(opening time) and never creates a ticket issued after `now`. An earlier
time throws an `ArgumentError`.

## Storage trade-offs

The app uses SQLite through **sqflite**. The full comparison with drift,
Hive, Isar and shared_preferences, and the costs of this choice, is in
[`docs/storage-tradeoffs.md`](docs/storage-tradeoffs.md). In short:

- **Why:** queue position is a fast indexed count; the database enforces the
  queue rules (one active ticket per office, unique numbers, valid statuses);
  transactions; simple versioned migrations; the same code runs in the app,
  the generator and the tests.
- **Costs:** hand-written SQL and mapping; no built-in live UI updates; old
  SQLite on Android 7–10 (no upsert or window functions, so neither is used);
  no web support; dates stored as text.

## Tests

`flutter test` runs 96 tests:

| File | Covers |
|---|---|
| `entities_test.dart` | Ticket codes, statuses, wait estimate, staleness |
| `sqlite_queue_repository_test.dart` | Office upsert, line order, positions, my position and how fresh it is, one active ticket per office, unique numbers, offline ticket and sync (including a clashing number), cancel, one change event per write and none for a failed write, `saveQueueUpdate`, data kept after reopening |
| `sample_data_generator_test.dart` | Exactly 1000 rows, same seed = same data, any time after opening with no future tickets, loaded data is consistent |
| `dashboard_controller_test.dart` | Against real SQLite: loading until ready, preparation errors shown, state follows storage (take, sync, move up, cancel) with no refresh calls, bursts of writes coalesced, no rebuild for unchanged data, warning appears as data ages, the queue moving on the server reaching the screen |
| `queue_dashboard_screen_test.dart` | Loading skeleton, both custom widgets' text, live update when storage changes (position, "You're next", called), out-of-date warning, take and cancel a ticket, error message, no-data empty state, side-by-side layout on wide screens |
| `api_client_test.dart`, `network_monitor_test.dart` | Timeouts, retries, backoff, Offline mode, reachability checks |
| `mock_queue_server_test.dart` | The server's API and simulated networks |
| `queue_sync_service_test.dart` | Optimistic updates, undo, offline changes, lost answers, syncing on 2G |
| `sync_edge_cases_test.dart` | Server restarts, cancelling while a ticket is being sent, HTML error pages, stalled downloads |
| `sync_payload_test.dart` | Measures sync payloads on Wi-Fi and 2G |
| `ticket_security_test.dart` | Encryption, edited tickets put right, encrypting an older database |
| `mock_server_host_test.dart` | The mock server stops with the app |

## Fixes

Found while checking the first version; each now has a test.

| Problem | Fix |
|---|---|
| **Old data shown as current.** Recalculating positions on the phone stamped them with the current time. A ticket taken offline at 15:00 from data synced at 10:00 showed "As of 15:00" with no warning. | `getMyPosition` uses the older of the recalculation time and the office's `syncedAt`, so it now shows "As of 10:00 · may be out of date". |
| **Raw database error on sync.** `markSynced` with a number already used in the line threw a SQLite exception. | It throws a `QueueException`, like `saveTickets`, and the ticket stays pending. |
| **Generator crash before opening.** `generateSampleQueueData` with a time at or before 09:00 crashed (`RangeError`), and before 11:30 the closed office got tickets issued after `now`. | Times at or before 09:00 throw a clear `ArgumentError`; no ticket is issued after `now`. The script itself always uses 12:30. |
