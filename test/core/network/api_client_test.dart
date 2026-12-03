import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:queue_system/core/network/api_client.dart';
import 'package:queue_system/core/network/network_monitor.dart';
import 'package:queue_system/features/queue/data/remote/mock_queue_server.dart';
import 'package:queue_system/features/queue/data/remote/network_profile.dart';

/// The API client against the real mock server, with faults scripted
/// through `failNext` so every case is exact. Backoff waits are recorded
/// instead of slept, so the tests run in milliseconds.
void main() {
  late MockQueueServer server;
  late List<Duration> waits;
  late List<RequestLog> logs;

  setUp(() async {
    server = await MockQueueServer.start(random: Random(1), ticketCount: 200);
    addTearDown(server.close);
    waits = [];
    logs = [];
  });

  ApiClient client({
    RetryPolicy retry = const RetryPolicy(),
    NetworkTimeouts timeouts = const NetworkTimeouts(),
    NetworkMonitor? monitor,
  }) {
    final c = ApiClient(
      baseUrl: server.baseUrl,
      retry: retry,
      timeouts: timeouts,
      monitor: monitor,
      random: Random(7),
      sleep: (d) async => waits.add(d),
    );
    c.exchanges.listen(logs.add);
    addTearDown(c.close);
    return c;
  }

  test('GET returns JSON and logs what crossed the network', () async {
    final json = await client().get('/v1/sync', query: {'since': '0'});
    expect((json! as Map)['tickets'], isNotEmpty);
    await pumpEventQueue();
    final log = logs.single;
    expect(log.ok, isTrue);
    expect(log.statusCode, 200);
    // gzip: far fewer bytes on the wire than the JSON itself.
    expect(log.wireBytes, lessThan(log.bodyBytes ~/ 4));
    expect(log.wireBytes, server.bytesSent);
  });

  test('503 is retried with growing waits, honouring Retry-After', () async {
    server.failNext.addAll(['503', '503', '503']);
    final c = client(
      retry: const RetryPolicy(
        maxAttempts: 5,
        baseDelay: Duration(seconds: 2),
        maxDelay: Duration(seconds: 30),
      ),
    );
    await c.get('/v1/health');
    expect(server.requestCount, 4);
    expect(waits, hasLength(3));
    // Each wait is within [half, full] of 2 s, 4 s, 8 s ...
    for (final (i, w) in waits.indexed) {
      final cap = const Duration(seconds: 2) * pow(2, i);
      expect(w, greaterThanOrEqualTo(cap ~/ 2), reason: 'wait $i');
      expect(w, lessThanOrEqualTo(cap), reason: 'wait $i');
    }
    // ... and never shorter than the server's Retry-After (1 s).
    expect(waits.every((w) => w >= const Duration(seconds: 1)), isTrue);
  });

  test('429 waits at least as long as the server asks', () async {
    server.failNext.add('429');
    await client(
      retry: const RetryPolicy(baseDelay: Duration(milliseconds: 10)),
    ).get('/v1/health');
    expect(waits.single, const Duration(seconds: 2));
  });

  test('a request that never answers times out and is retried', () async {
    server.failNext.add('hang');
    final c = client(
      timeouts: const NetworkTimeouts(response: Duration(milliseconds: 300)),
    );
    final watch = Stopwatch()..start();
    await c.get('/v1/health');
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    await pumpEventQueue();
    expect(logs.first.error!.kind, ApiErrorKind.timeout);
    expect(logs.last.ok, isTrue);
  });

  test('a dropped connection counts as offline and is retried', () async {
    server.failNext.add('drop');
    await client().get('/v1/health');
    await pumpEventQueue();
    expect(logs.first.error!.kind, ApiErrorKind.offline);
    expect(logs, hasLength(2));
  });

  test('gives up after the last attempt with the reason', () async {
    server.failNext.addAll(['503', '503', '503', '503']);
    await expectLater(
      client().get('/v1/health'),
      throwsA(
        isA<ApiException>()
            .having((e) => e.kind, 'kind', ApiErrorKind.server)
            .having((e) => e.statusCode, 'status', 503),
      ),
    );
    expect(server.requestCount, 4);
    expect(waits, hasLength(3));
  });

  test('a bad request (4xx) is not retried', () async {
    await expectLater(
      client().get('/v1/nope'),
      throwsA(
        isA<ApiException>().having((e) => e.kind, 'kind', ApiErrorKind.client),
      ),
    );
    expect(server.requestCount, 1);
    expect(waits, isEmpty);
  });

  test('a POST is retried only when marked idempotent', () async {
    final body = {
      'changes': [
        {'op': 'create', 'id': 'local-x', 'o': 'main', 's': 'B', 'i': 0},
      ],
    };
    server.failNext.add('503');
    await expectLater(
      client().post('/v1/changes', body),
      throwsA(isA<ApiException>()),
    );
    expect(server.requestCount, 1);

    // The answer is lost after the server applied it; the retry gets the
    // same result and no second ticket is created.
    server.failNext.add('drop-after');
    final r = await client().post('/v1/changes', body, idempotent: true);
    final results = (r! as Map)['results'] as List;
    expect((results.single as Map)['ok'], isTrue);
    final sync =
        (await client().get('/v1/sync', query: {'since': '0'}))! as Map;
    expect(
      (sync['tickets'] as List).where((t) => (t as Map)['id'] == 'local-x'),
      hasLength(1),
    );
  });

  test('Offline mode sends nothing', () async {
    final monitor = NetworkMonitor()..offlineMode = true;
    addTearDown(monitor.dispose);
    await expectLater(
      client(monitor: monitor).get('/v1/health'),
      throwsA(
        isA<ApiException>().having((e) => e.kind, 'kind', ApiErrorKind.offline),
      ),
    );
    expect(server.requestCount, 0);
  });

  test('reports reachability to the monitor', () async {
    final monitor = NetworkMonitor(minProbeDelay: const Duration(hours: 1));
    addTearDown(monitor.dispose);
    server.profile = NetworkProfile.noConnection;
    await expectLater(
      client(monitor: monitor, retry: RetryPolicy.none).get('/v1/health'),
      throwsA(isA<ApiException>()),
    );
    expect(monitor.reachability, Reachability.offline);
    server.profile = NetworkProfile.wifi;
    await client(monitor: monitor).get('/v1/health');
    expect(monitor.reachability, Reachability.online);
  });

  test('backoff doubles each time and stops at the cap', () {
    const policy = RetryPolicy(
      baseDelay: Duration(seconds: 1),
      maxDelay: Duration(seconds: 8),
    );
    final r = Random(3);
    for (final (attempt, cap) in [
      (1, 1),
      (2, 2),
      (3, 4),
      (4, 8),
      (5, 8),
      (9, 8),
    ]) {
      for (var i = 0; i < 20; i++) {
        final d = policy.backoff(attempt, r);
        expect(d.inMicroseconds, inInclusiveRange(cap * 500000, cap * 1000000));
      }
    }
  });
}
