import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:queue_system/features/queue/data/remote/queue_api.dart';
import 'package:queue_system/core/network/api_client.dart';
import 'package:queue_system/features/queue/data/remote/mock_queue_server.dart';
import 'package:queue_system/features/queue/data/remote/mock_server_host.dart';
import 'package:queue_system/features/queue/data/remote/network_profile.dart';

void main() {
  late MockQueueServer server;
  late HttpClient http;

  setUp(() async {
    server = await MockQueueServer.start(random: Random(1), ticketCount: 300);
    http = HttpClient();
    addTearDown(() async {
      http.close(force: true);
      await server.close();
    });
  });

  Future<Map<String, Object?>> call(
    String method,
    String path, [
    Object? body,
  ]) async {
    final req = await http.openUrl(method, server.baseUrl.resolve(path));
    if (body != null) req.write(jsonEncode(body));
    final res = await req.close();
    return jsonDecode(await utf8.decoder.bind(res).join())
        as Map<String, Object?>;
  }

  List<Map<String, Object?>> tickets(Map<String, Object?> page) =>
      (page['tickets']! as List).cast();

  test('first sync: offices and active tickets; then only changes', () async {
    final full = await call('GET', '/v1/sync?since=0');
    expect((full['offices']! as List), hasLength(4));
    expect(
      tickets(
        full,
      ).every((t) => ['waiting', 'called', 'serving'].contains(t['st'])),
      isTrue,
    );
    final cursor = full['cursor']! as int;
    expect(tickets(await call('GET', '/v1/sync?since=$cursor')), isEmpty);

    await call('POST', '/v1/dev/advance', {'o': 'main', 's': 'A'});
    final delta = await call('GET', '/v1/sync?since=$cursor');
    expect(tickets(delta).map((t) => t['st']).toSet(), containsAll(['called']));
    expect((delta['offices']! as List).single, containsPair('id', 'main'));
  });

  test('create: numbered, idempotent, refused at a closed office', () async {
    Future<Map<String, Object?>> create(String id, String office) async {
      final r = await call('POST', '/v1/changes', {
        'changes': [
          {'op': 'create', 'id': id, 'o': office, 's': 'B', 'i': 0},
        ],
      });
      return ((r['results']! as List).single as Map).cast();
    }

    final first = await create('local-1', 'main');
    expect(first['ok'], isTrue);
    final number = (first['ticket']! as Map)['n'];
    expect(number, isA<int>());
    // Same id again (a retry): same ticket, same number.
    expect(((await create('local-1', 'main'))['ticket']! as Map)['n'], number);

    final closed = await create('local-2', 'airport');
    expect(closed['ok'], isFalse);
    expect(closed['error'], 'office_closed');
    expect(closed['message'], contains('closed'));
  });

  test('cancel: works while waiting, refused once called', () async {
    await call('POST', '/v1/changes', {
      'changes': [
        {'op': 'create', 'id': 'mine', 'o': 'north', 's': 'C', 'i': 0},
      ],
    });
    // Serve the line until "mine" is called.
    for (var i = 0; i < 200; i++) {
      final r = await call('POST', '/v1/dev/advance', {'o': 'north', 's': 'C'});
      if (r['called'] != null &&
          tickets(
            await call('GET', '/v1/sync?since=0'),
          ).where((t) => t['id'] == 'mine').every((t) => t['st'] == 'called')) {
        break;
      }
    }
    final r = await call('POST', '/v1/changes', {
      'changes': [
        {'op': 'cancel', 'id': 'mine'},
      ],
    });
    final result = ((r['results']! as List).single as Map)
        .cast<String, Object?>();
    expect(result['ok'], isFalse);
    expect(result['error'], 'too_late');
    expect((result['ticket']! as Map)['st'], 'called');
  });

  test(
    'no signal drops every request, but dev endpoints still answer',
    () async {
      server.profile = NetworkProfile.noConnection;
      await expectLater(
        call('GET', '/v1/health'),
        throwsA(anyOf(isA<HttpException>(), isA<SocketException>())),
      );
      final controls = MockServerControls(server.baseUrl);
      addTearDown(controls.close);
      await controls.setNetwork(NetworkProfile.wifi);
      expect((await call('GET', '/v1/health'))['ok'], isTrue);
    },
  );

  test('2G is slow: about 5 KB/s plus a second of delay', () async {
    server.profile = const NetworkProfile(
      name: '2g-clean',
      label: '2G',
      minLatency: Duration(milliseconds: 600),
      maxLatency: Duration(milliseconds: 600),
      bytesPerSecond: 5 * 1024,
    );
    http.autoUncompress = false; // count the bytes actually sent
    final watch = Stopwatch()..start();
    final req = await http.getUrl(server.baseUrl.resolve('/v1/sync?since=0'));
    req.headers.set('accept-encoding', 'gzip');
    final res = await req.close();
    final bytes = await res.fold<int>(0, (n, d) => n + d.length);
    final expected = 600 + bytes * 1000 ~/ (5 * 1024);
    expect(
      watch.elapsedMilliseconds,
      inInclusiveRange(expected - 100, expected + 1500),
    );
  });

  for (final hour in [0, 8, 11, 20]) {
    test('"now serving" follows the queue at $hour:00', () async {
      final server = await MockQueueServer.start(
        ticketCount: 300,
        clock: () => DateTime(2026, 12, 5, hour, 20),
      );
      addTearDown(server.close);
      final called = server.advance()!;
      final client = ApiClient(baseUrl: server.baseUrl);
      addTearDown(client.close);
      final page = await QueueApi(client).fetchChanges(0);
      final main = page.offices.firstWhere((o) => o.officeId == 'main');
      expect(main.nowServing, called.code);
    });
  }
}
