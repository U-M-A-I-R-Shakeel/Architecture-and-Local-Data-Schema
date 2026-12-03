import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:queue_system/core/network/api_client.dart';
import 'package:queue_system/features/queue/data/remote/mock_queue_server.dart';
import 'package:queue_system/features/queue/data/remote/network_profile.dart';
import 'package:queue_system/features/queue/data/remote/queue_api.dart';
import 'package:queue_system/features/queue/data/sqlite_queue_repository.dart';
import 'package:queue_system/features/queue/data/sync/queue_sync_service.dart';
import 'package:queue_system/features/queue/data/sync/sync_status.dart';
import 'package:queue_system/features/queue/domain/entities/enums.dart';

import '../../helpers.dart';

/// Things that go wrong between a phone and a server on a bad connection:
/// restarts, lost answers, and changes of mind while a request is under way.
void main() {
  late SqliteQueueRepository repo;

  setUp(() async {
    final (db, r) = await openRepo();
    repo = r;
    addTearDown(() async {
      await repo.dispose();
      await db.close();
    });
  });

  Future<MockQueueServer> startServer() async {
    final s = await MockQueueServer.start(random: Random(1), ticketCount: 300);
    addTearDown(s.close);
    return s;
  }

  QueueSyncService connect(MockQueueServer server) {
    final client = ApiClient(
      baseUrl: server.baseUrl,
      retry: const RetryPolicy(
        maxAttempts: 2,
        baseDelay: Duration(milliseconds: 5),
      ),
    );
    final sync = QueueSyncService(
      repository: repo,
      api: QueueApi(client),
      interval: const Duration(hours: 1),
    );
    addTearDown(() {
      sync.dispose();
      client.close();
    });
    return sync;
  }

  Future<String> takeTicket(String office) async =>
      (await repo.requestTicketOffline(
        officeId: office,
        serviceCode: 'A',
        now: DateTime.now(),
      )).id;

  group('the server restarted with fresh data', () {
    test('changes made since the restart still arrive', () async {
      final old = await startServer();
      for (var i = 0; i < 10; i++) {
        old.advance();
      }
      await connect(old).syncNow();

      final fresh = await startServer();
      final called = fresh.advance()!;
      final sync = connect(fresh);
      await sync.syncNow();
      expect(sync.status.value.phase, SyncPhase.upToDate);
      expect((await repo.getOfficeStatus('main'))!.nowServing, called.code);
      final waiting = await repo.getQueue(
        'main',
        called.serviceDate,
        statuses: {TicketStatus.waiting},
      );
      expect(
        waiting.length,
        (await repo.getOfficeStatus('main'))!.waitingCount,
      );
    });

    test('a reused ticket number does not jam syncing', () async {
      final old = await startServer();
      final first = connect(old);
      await first.syncNow();
      final before = await takeTicket('main');
      await first.syncNow();
      final number = (await repo.getTicket(before))!.number;
      while (old.advance()?.id != before) {}
      old.advance(); // being served
      old.advance(); // completed
      await first.syncNow();
      expect((await repo.getTicket(before))!.status, TicketStatus.completed);

      final after = await takeTicket('main');
      final sync = connect(await startServer());
      await sync.syncNow();
      await sync.syncNow();
      expect(sync.status.value.phase, SyncPhase.upToDate);
      final t = (await repo.getTicket(after))!;
      expect(t.syncState, SyncState.synced);
      expect(t.number, number);
    });

    test('the user keeps their place in the queue system', () async {
      final first = connect(await startServer());
      await first.syncNow();
      final mine = await takeTicket('main');
      await first.syncNow();

      final sync = connect(await startServer());
      await sync.syncNow();
      await sync.syncNow();
      final t = (await repo.getTicket(mine))!;
      expect(t.isMine, isTrue);
      expect(t.status, TicketStatus.waiting);
      expect(t.syncState, SyncState.synced);
      // The new server really knows it: it can be cancelled there.
      await repo.cancelMyTicket(mine, now: DateTime.now());
      final notices = <SyncNotice>[];
      sync.notices.listen(notices.add);
      await sync.syncNow();
      await pumpEventQueue();
      expect(notices, isEmpty);
      expect((await repo.getTicket(mine))!.status, TicketStatus.cancelled);
    });
  });

  group('cancelling a ticket the server may already have', () {
    Future<void> expectCancelledEverywhere(
      MockQueueServer server,
      QueueSyncService sync,
      String id,
    ) async {
      await sync.syncNow();
      await sync.syncNow();
      expect(sync.status.value.pending, 0);
      expect((await repo.getMyTickets(activeOnly: true)), isEmpty);
      // Walk the whole line: nobody calls a ticket its owner cancelled.
      final calledIds = <String>[];
      for (var t = server.advance(); t != null; t = server.advance()) {
        calledIds.add(t.id);
      }
      expect(calledIds, isNot(contains(id)));
    }

    test('while it is being sent', () async {
      final server = await startServer();
      final sync = connect(server);
      await sync.syncNow();
      final id = await takeTicket('main');
      server.profile = const NetworkProfile(
        name: 'slow',
        label: 'Slow',
        minLatency: Duration(milliseconds: 200),
        maxLatency: Duration(milliseconds: 200),
      );
      final sending = sync.syncNow();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await repo.cancelMyTicket(id, now: DateTime.now());
      await sending;
      server.profile = NetworkProfile.wifi;
      await expectCancelledEverywhere(server, sync, id);
    });

    test('after every answer was lost', () async {
      final server = await startServer();
      final sync = connect(server);
      await sync.syncNow();
      final id = await takeTicket('main');
      server.failNext.addAll(['drop-after', 'drop-after']);
      await sync.syncNow();
      expect(sync.status.value.phase, SyncPhase.offline);
      await repo.cancelMyTicket(id, now: DateTime.now());
      await expectCancelledEverywhere(server, sync, id);
    });
  });

  group('API client', () {
    Future<(HttpServer, ApiClient)> raw(
      void Function(HttpRequest) handle, {
      NetworkTimeouts timeouts = const NetworkTimeouts(),
    }) async {
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      http.listen(handle);
      final client = ApiClient(
        baseUrl: Uri.parse('http://127.0.0.1:${http.port}'),
        timeouts: timeouts,
        sleep: (_) async {},
      );
      addTearDown(() async {
        client.close();
        await http.close(force: true);
      });
      return (http, client);
    }

    test('a 502 with an HTML error page is retried', () async {
      var requests = 0;
      final (_, client) = await raw((req) {
        final ok = ++requests > 1;
        req.response
          ..statusCode = ok ? 200 : 502
          ..write(ok ? '{"ok":true}' : '<html>Bad Gateway</html>')
          ..close();
      });
      expect(await client.get('/'), {'ok': true});
      expect(requests, 2);
    });

    test('a download that times out half-way is really stopped', () async {
      final disconnected = Completer<void>();
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((socket) {
        void gone([Object? _]) {
          if (!disconnected.isCompleted) disconnected.complete();
        }

        socket.add(
          utf8.encode('HTTP/1.1 200 OK\r\ncontent-length: 1000\r\n\r\n{'),
        );
        socket.listen((_) {}, onDone: gone, onError: gone);
        socket.done.then(gone, onError: gone);
      });
      final client = ApiClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        timeouts: const NetworkTimeouts(response: Duration(milliseconds: 200)),
        retry: RetryPolicy.none,
      );
      addTearDown(() async {
        client.close();
        await server.close();
      });
      await expectLater(
        client.get('/'),
        throwsA(
          isA<ApiException>().having(
            (e) => e.kind,
            'kind',
            ApiErrorKind.timeout,
          ),
        ),
      );
      await disconnected.future.timeout(const Duration(seconds: 2));
    });
  });

  test('starting up syncs once, not twice', () async {
    final server = await startServer();
    final sync = connect(server);
    await sync.start();
    expect(sync.status.value.phase, SyncPhase.upToDate);
    expect(server.requestCount, 1);
  });
}
