// Runs the mock queue server on its own, for trying the API with curl or
// pointing a debug build at it.
//
//   dart run tool/mock_server.dart [--port 8080] [--profile wifi|3g|2g|offline]
//
//   curl -s --compressed 'http://127.0.0.1:8080/v1/sync?since=0' | head -c 400
//   curl -s -X POST localhost:8080/v1/dev/network -d '{"profile":"2g"}'
//   curl -s -X POST localhost:8080/v1/dev/advance -d '{"o":"main","s":"A"}'
import 'dart:io';

import 'package:queue_system/features/queue/data/remote/mock_queue_server.dart';
import 'package:queue_system/features/queue/data/remote/network_profile.dart';

Future<void> main(List<String> args) async {
  String? arg(String name) {
    final i = args.indexOf('--$name');
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  final server = await MockQueueServer.start(
    port: int.parse(arg('port') ?? '8080'),
    profile: NetworkProfile.byName(arg('profile') ?? 'wifi'),
    log: (line) => stdout.writeln(
      '${DateTime.now().toIso8601String().substring(11, 19)} $line',
    ),
  );
  stdout.writeln(
    'Mock queue server on ${server.baseUrl} '
    '(network: ${server.profile.label}). Ctrl+C to stop.',
  );
  ProcessSignal.sigint.watch().first.then((_) async {
    await server.close();
    exit(0);
  });
}
