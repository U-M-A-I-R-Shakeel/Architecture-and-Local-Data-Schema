import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:queue_system/core/network/api_client.dart';
import 'package:queue_system/features/queue/data/remote/mock_queue_server.dart';
import 'package:queue_system/features/queue/data/remote/network_profile.dart';
import 'package:queue_system/features/queue/data/remote/queue_api.dart';
import 'package:queue_system/features/queue/data/sync/queue_sync_service.dart';
import 'package:queue_system/features/queue/data/sync/sync_status.dart';

import '../../helpers.dart';

/// 2G speed and delay without random faults, so timings repeat.
const _clean2G = NetworkProfile(
  name: '2g-clean',
  label: '2G',
  minLatency: Duration(milliseconds: 1000),
  maxLatency: Duration(milliseconds: 1000),
  bytesPerSecond: 5 * 1024,
);

/// Measures and logs the payload of standard syncs, through the real path
/// (SQLite → sync service → API client → HTTP → mock server with 1000
/// tickets), and keeps them within budget so they can't silently grow.
///
/// Prints a table; run alone with
/// `flutter test test/features/queue/sync_payload_test.dart`.
void main() {
  final rows = <String>[];

  tearDownAll(() {
    // ignore: avoid_print
    print(
      '\n| Network | Sync | Requests | Sent | Received (gzip) | '
      'Received (JSON) | Tickets | Time |\n|---|---|---|---|---|---|---|---|\n'
      '${rows.join('\n')}',
    );
  });

  for (final profile in [NetworkProfile.wifi, _clean2G]) {
    test(
      'standard sync payloads on ${profile.label}',
      () async {
        final server = await MockQueueServer.start(
          profile: profile,
          ticketCount: 1000,
          random: Random(42),
        );
        final (db, repo) = await openRepo();
        final client = ApiClient(baseUrl: server.baseUrl);
        final sync = QueueSyncService(
          repository: repo,
          api: QueueApi(client),
          interval: const Duration(hours: 1),
        );
        addTearDown(() async {
          sync.dispose();
          client.close();
          await repo.dispose();
          await db.close();
          await server.close();
        });

        Future<SyncPayload> measure(String what) async {
          await sync.syncNow();
          final s = sync.status.value;
          expect(s.phase, SyncPhase.upToDate, reason: s.message);
          final p = s.lastPayload!;
          // ignore: avoid_print
          print('[${profile.label}] $what: $p');
          rows.add(
            '| ${profile.label} | $what | ${p.requests} | '
            '${formatBytes(p.requestBytes)} | ${formatBytes(p.wireBytes)} | '
            '${formatBytes(p.bodyBytes)} | ${p.ticketsReceived} | '
            '${(p.duration.inMilliseconds / 1000).toStringAsFixed(2)} s |',
          );
          return p;
        }

        final full = await measure('First sync (full)');
        server.advance();
        final delta = await measure('Next customer served');
        await repo.requestTicketOffline(
          officeId: 'main',
          serviceCode: 'B',
          now: DateTime.now(),
        );
        final push = await measure('Take a ticket (send + download)');

        // Budgets: a first sync must fit in a few seconds of 2G, an
        // ordinary one in well under a kilobyte.
        expect(full.wireBytes, lessThan(8 * 1024));
        expect(full.requests, 1);
        expect(delta.wireBytes, lessThan(1024));
        expect(push.requests, 2); // one push, one pull
        expect(push.requestBytes, lessThan(200));
        if (profile == _clean2G) {
          expect(full.duration, lessThan(const Duration(seconds: 5)));
          expect(delta.duration, lessThan(const Duration(seconds: 2)));
        }
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  }
}
