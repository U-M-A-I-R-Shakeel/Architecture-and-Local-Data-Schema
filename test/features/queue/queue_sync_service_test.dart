import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:queue_system/core/network/api_client.dart';
import 'package:queue_system/core/network/network_monitor.dart';
import 'package:queue_system/features/queue/data/remote/mock_queue_server.dart';
import 'package:queue_system/features/queue/data/remote/network_profile.dart';
import 'package:queue_system/features/queue/data/remote/queue_api.dart';
import 'package:queue_system/features/queue/data/sqlite_queue_repository.dart';
import 'package:queue_system/features/queue/data/sync/queue_sync_service.dart';
import 'package:queue_system/features/queue/data/sync/sync_status.dart';
import 'package:queue_system/features/queue/domain/entities/enums.dart';
import 'package:queue_system/features/queue/domain/queue_repository.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers.dart';

/// The whole path, for real: SQLite repository ↔ sync service ↔ API client
/// ↔ HTTP ↔ mock server. Only waits are shortened.
void main() {
  late MockQueueServer server;
  late Database db;
  late SqliteQueueRepository repo;
  late NetworkMonitor monitor;
  late QueueSyncService sync;
  late List<SyncNotice> notices;

  Future<void> setUpAll({
    NetworkProfile profile = NetworkProfile.wifi,
    NetworkTimeouts timeouts = const NetworkTimeouts(),
    int seed = 1,
  }) async {
    server = await MockQueueServer.start(
      random: Random(seed),
      ticketCount: 300,
      profile: profile,
    );
    (db, repo) = await openRepo();
    monitor = NetworkMonitor(minProbeDelay: const Duration(hours: 1));
    final client = ApiClient(
      baseUrl: server.baseUrl,
      monitor: monitor,
      timeouts: timeouts,
      random: Random(seed),
      retry: const RetryPolicy(
        maxAttempts: 4,
        baseDelay: Duration(milliseconds: 5),
        maxDelay: Duration(milliseconds: 40),
      ),
    );
    sync = QueueSyncService(
      repository: repo,
      api: QueueApi(client),
      monitor: monitor,
      interval: const Duration(hours: 1), // tests call syncNow themselves
    );
    notices = [];
    sync.notices.listen(notices.add);
    addTearDown(() async {
      sync.dispose();
      monitor.dispose();
      client.close();
      await repo.dispose();
      await db.close();
      await server.close();
    });
  }

  test(
    'first sync downloads the queue and measures it; next is tiny',
    () async {
      await setUpAll();
      await sync.syncNow();
      final s = sync.status.value;
      expect(s.phase, SyncPhase.upToDate);
      expect((await repo.getOffices()), hasLength(4));
      expect(await repo.countTickets(), greaterThan(30));

      final full = s.lastPayload!;
      expect(full.fullSync, isTrue);
      expect(full.requests, 1);
      expect(full.officesReceived, 4);
      expect(full.wireBytes, lessThan(full.bodyBytes ~/ 4)); // gzip
      expect(await repo.readMeta(QueueSyncService.cursorKey), isNotNull);

      await sync.syncNow();
      final delta = sync.status.value.lastPayload!;
      expect(delta.fullSync, isFalse);
      expect(delta.ticketsReceived, 0);
      expect(delta.wireBytes, lessThan(200));
    },
  );

  test(
    'optimistic: a ticket shows at once, then gets its real number',
    () async {
      await setUpAll();
      await sync.syncNow();
      final t = await repo.requestTicketOffline(
        officeId: 'main',
        serviceCode: 'B',
        now: DateTime.now(),
      );
      // Visible immediately, before any network.
      expect(t.code, 'B-…');
      expect(t.syncState, SyncState.pendingCreate);
      expect((await repo.getMyPosition(t.id))!.position, greaterThan(0));

      await sync.syncNow();
      final synced = (await repo.getTicket(t.id))!;
      expect(synced.syncState, SyncState.synced);
      expect(synced.number, isNotNull);
      expect(synced.isMine, isTrue);
      expect(sync.status.value.pending, 0);
      expect(sync.status.value.lastPayload!.changesSent, 1);
    },
  );

  test('a refused change is undone and explained', () async {
    await setUpAll();
    await sync.syncNow();
    // This phone still believes the airport office is open.
    final airport = (await repo.getOfficeStatus('airport'))!;
    await repo.saveOfficeStatuses([airport.copyWith(isOpen: true)]);
    final t = await repo.requestTicketOffline(
      officeId: 'airport',
      serviceCode: 'A',
      now: DateTime.now(),
    );

    await sync.syncNow();
    await pumpEventQueue();
    expect(await repo.getTicket(t.id), isNull);
    expect(notices.single.message, contains('closed'));
    expect(notices.single.message, contains('removed'));
  });

  test('a refused cancel goes back to what the server says', () async {
    await setUpAll();
    await sync.syncNow();
    final t = await repo.requestTicketOffline(
      officeId: 'north',
      serviceCode: 'C',
      now: DateTime.now(),
    );
    await sync.syncNow();
    // Meanwhile the office calls the ticket; this phone hasn't heard yet.
    while (server.advance(officeId: 'north', serviceCode: 'C')?.id != t.id) {}
    await repo.cancelMyTicket(t.id, now: DateTime.now());
    expect((await repo.getTicket(t.id))!.status, TicketStatus.cancelled);

    await sync.syncNow();
    await pumpEventQueue();
    final back = (await repo.getTicket(t.id))!;
    expect(back.status, TicketStatus.called);
    expect(back.syncState, SyncState.synced);
    expect(notices.single.message, contains('already called'));
  });

  test('no connection: changes wait on the phone, then go when back', () async {
    await setUpAll();
    await sync.syncNow();
    server.profile = NetworkProfile.noConnection;
    final t = await repo.requestTicketOffline(
      officeId: 'main',
      serviceCode: 'A',
      now: DateTime.now(),
    );
    await sync.syncNow();
    expect(sync.status.value.phase, SyncPhase.offline);
    expect(sync.status.value.pending, 1);
    expect(sync.status.value.nextRetryAt, isNotNull);
    expect(monitor.reachability, Reachability.offline);
    expect((await repo.getTicket(t.id))!.syncState, SyncState.pendingCreate);

    server.profile = NetworkProfile.wifi;
    await sync.syncNow();
    expect(sync.status.value.phase, SyncPhase.upToDate);
    expect((await repo.getTicket(t.id))!.syncState, SyncState.synced);
    expect(monitor.reachability, Reachability.online);
  });

  test('a lost answer is retried without creating the ticket twice', () async {
    await setUpAll();
    await sync.syncNow();
    final t = await repo.requestTicketOffline(
      officeId: 'city',
      serviceCode: 'A',
      now: DateTime.now(),
    );
    server.failNext.add('drop-after'); // server applies it, answer is lost
    await sync.syncNow();
    expect(sync.status.value.phase, SyncPhase.upToDate);
    expect(sync.status.value.lastPayload!.requests, greaterThanOrEqualTo(3));
    final mine = (await repo.getMyTickets()).single;
    expect(mine.id, t.id);
    expect(mine.syncState, SyncState.synced);
  });

  test('Offline mode: nothing is sent; switching it off syncs', () async {
    await setUpAll();
    await sync.syncNow();
    sync.start();
    final before = server.requestCount;
    monitor.offlineMode = true;
    await repo.requestTicketOffline(
      officeId: 'main',
      serviceCode: 'C',
      now: DateTime.now(),
    );
    await sync.syncNow();
    expect(server.requestCount, before);
    expect(sync.status.value.phase, SyncPhase.offlineMode);
    expect(sync.status.value.pending, 1);

    monitor.offlineMode = false;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(server.requestCount, greaterThan(before));
    expect(sync.status.value.phase, SyncPhase.upToDate);
    expect(sync.status.value.pending, 0);
  });

  test(
    'a successful sync keeps the position "fresh" even with no changes',
    () async {
      await setUpAll();
      await sync.syncNow();
      final t = await repo.requestTicketOffline(
        officeId: 'main',
        serviceCode: 'A',
        now: DateTime.now(),
      );
      await sync.syncNow();
      final asOf1 = (await repo.getMyPosition(t.id))!.asOf;
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await sync.syncNow();
      expect((await repo.getMyPosition(t.id))!.asOf.isAfter(asOf1), isTrue);
    },
  );

  test('on 2G (failures, hangs, slow) it still gets there', () async {
    // Real 2G fault rates, delays shrunk 100x so the test is quick.
    await setUpAll(
      profile: NetworkProfile.twoG.scaled(0.01),
      timeouts: const NetworkTimeouts(response: Duration(milliseconds: 400)),
      seed: 4,
    );
    // Nothing downloaded yet, so there is no office to take a ticket at.
    await expectLater(
      repo.requestTicketOffline(
        officeId: 'main',
        serviceCode: 'A',
        now: DateTime.now(),
      ),
      throwsA(isA<QueueException>()),
    );

    var syncs = 0;
    while (sync.status.value.phase != SyncPhase.upToDate && syncs < 10) {
      await sync.syncNow();
      syncs++;
    }
    expect(sync.status.value.phase, SyncPhase.upToDate);

    final mine = await repo.requestTicketOffline(
      officeId: 'main',
      serviceCode: 'A',
      now: DateTime.now(),
    );
    for (var i = 0; i < 10; i++) {
      await sync.syncNow();
      if ((await repo.getTicket(mine.id))!.syncState == SyncState.synced) {
        break;
      }
    }
    expect((await repo.getTicket(mine.id))!.syncState, SyncState.synced);
    expect(server.requestCount, greaterThanOrEqualTo(2));
  });
}
