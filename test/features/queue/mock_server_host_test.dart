import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:queue_system/features/queue/data/remote/mock_server_host.dart';

/// Stands in for the app: starts the server, then goes away without stopping
/// it, as when Android destroys the screen to free memory.
Future<void> _app(SendPort port) async {
  final host = await MockServerHost.start();
  port.send(host.baseUrl.port);
}

void main() {
  test('the mock server stops when the app goes away', () async {
    final port = ReceivePort();
    final app = await Isolate.spawn(_app, port.sendPort);
    final serverPort = await port.first as int;
    final socket = await Socket.connect('127.0.0.1', serverPort);
    socket.destroy();

    app.kill(priority: Isolate.immediate);
    for (var i = 0; i < 50; i++) {
      try {
        (await Socket.connect('127.0.0.1', serverPort)).destroy();
      } on SocketException {
        return; // stopped
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    fail('The mock server is still running.');
  });
}
