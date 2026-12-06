import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'mock_queue_server.dart';
import 'network_profile.dart';

/// Runs [MockQueueServer] inside the app, on its own isolate.
///
/// The server does real work (building 1000 tickets, JSON, gzip, timers for
/// slow networks). On its own isolate none of that competes with the UI
/// thread, and the app talks to it over real HTTP on 127.0.0.1, exactly as
/// it would to a remote server.
class MockServerHost {
  MockServerHost._(this._isolate, this.baseUrl);

  final Isolate _isolate;
  final Uri baseUrl;

  static Future<MockServerHost> start({
    NetworkProfile profile = NetworkProfile.twoG,
  }) async {
    final ready = ReceivePort();
    final isolate = await Isolate.spawn(_main, (
      ready.sendPort,
      profile.name,
      Isolate.current,
    ), debugName: 'mock-queue-server');
    final port = await ready.first as int;
    ready.close();
    return MockServerHost._(isolate, Uri.parse('http://127.0.0.1:$port'));
  }

  static Future<void> _main((SendPort, String, Isolate) args) async {
    final (reply, profileName, app) = args;
    // On a phone short of memory, Android destroys the app's screen but keeps
    // the process. Without this the server would live on, and every reopening
    // would add another one.
    final appGone = ReceivePort();
    app.addOnExitListener(appGone.sendPort);
    final server = await MockQueueServer.start(
      profile: NetworkProfile.byName(profileName),
      // The port is known before the queue data is built, and connections
      // wait until then, so the app needn't.
      onBound: reply.send,
    );
    await appGone.first;
    await server.close();
    Isolate.exit();
  }

  void stop() => _isolate.kill(priority: Isolate.immediate);
}

/// Calls the mock server's dev endpoints. These are never slowed down or
/// failed, so the demo controls always work, even "offline".
class MockServerControls {
  MockServerControls(this.baseUrl, {HttpClient? httpClient})
    : _http = httpClient ?? HttpClient();

  final Uri baseUrl;
  final HttpClient _http;

  Future<Map<String, Object?>> _post(String path, Object body) async {
    final req = await _http.postUrl(baseUrl.replace(path: path));
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
    final res = await req.close();
    return jsonDecode(await utf8.decoder.bind(res).join())
        as Map<String, Object?>;
  }

  /// Switches how the server's network behaves (`wifi`, `3g`, `2g`,
  /// `offline`), and optionally scripts the next faults.
  Future<void> setNetwork(NetworkProfile profile, {List<String>? failNext}) =>
      _post('/v1/dev/network', {
        'profile': profile.name,
        'failNext': ?failNext,
      });

  /// Serves the next customer in a line. Returns the code called, if any.
  Future<String?> advance({
    String officeId = 'main',
    String serviceCode = 'A',
  }) async =>
      (await _post('/v1/dev/advance', {
            'o': officeId,
            's': serviceCode,
          }))['called']
          as String?;

  void close() => _http.close(force: true);
}
