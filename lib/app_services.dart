import 'dart:async';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'core/database/queue_database.dart';
import 'core/network/api_client.dart';
import 'core/network/network_monitor.dart';
import 'core/security/device_key.dart';
import 'core/security/ticket_cipher.dart';
import 'features/queue/data/remote/mock_server_host.dart';
import 'features/queue/data/remote/network_profile.dart';
import 'features/queue/data/remote/queue_api.dart';
import 'features/queue/data/sqlite_queue_repository.dart';
import 'features/queue/data/sync/queue_sync_service.dart';
import 'features/queue/presentation/dashboard_controller.dart';
import 'features/queue/presentation/demo_controller.dart';

/// Everything behind the screen. Started after the first frame, so the app
/// appears at once even on a slow phone.
class AppServices {
  AppServices._(
    this._db,
    this._server,
    this._client,
    this._repository,
    this.monitor,
    this.sync,
    this.controller,
    this.demo,
  );

  final Database _db;
  final MockServerHost _server;
  final ApiClient _client;
  final SqliteQueueRepository _repository;
  final NetworkMonitor monitor;
  final QueueSyncService sync;
  final DashboardController controller;
  final DemoController demo;

  /// The network the demo starts on. 2G, because that's what the app must
  /// survive; switch it from the network button in the app bar.
  static const _startProfile = NetworkProfile.twoG;

  static Future<AppServices> start() async {
    // Side by side: none of these needs the others.
    final cipherReady = DeviceKey.load().then(TicketCipher.new);
    final dbReady = _openDatabase(cipherReady);
    final serverReady = MockServerHost.start(profile: _startProfile);
    final TicketCipher cipher;
    final Database db;
    final MockServerHost server;
    try {
      (cipher, db, server) = await (cipherReady, dbReady, serverReady).wait;
    } catch (_) {
      dbReady.then((db) => db.close()).ignore();
      serverReady.then((server) => server.stop()).ignore();
      rethrow;
    }

    final repository = SqliteQueueRepository(db, cipher: cipher);
    await repository.checkTickets(now: DateTime.now());

    final monitor = NetworkMonitor();
    final client = ApiClient(baseUrl: server.baseUrl, monitor: monitor);
    final api = QueueApi(client);
    monitor.probe = api.health;
    final sync = QueueSyncService(
      repository: repository,
      api: api,
      monitor: monitor,
    );

    // First launch: nothing stored yet, so wait for the first sync. Later
    // launches show stored data at once and sync in the background.
    final firstLaunch = await repository.countTickets() == 0;
    final firstSync = sync.start();
    return AppServices._(
      db,
      server,
      client,
      repository,
      monitor,
      sync,
      DashboardController(
        repository: repository,
        ready: firstLaunch ? firstSync : null,
      )..start(),
      DemoController(
        controls: MockServerControls(server.baseUrl),
        repository: repository,
        sync: sync,
        profile: _startProfile,
      ),
    );
  }

  static Future<Database> _openDatabase(Future<TicketCipher> cipher) async =>
      QueueDatabase.open(
        databaseFactory,
        p.join(await getDatabasesPath(), QueueDatabase.fileName),
        encryptTickets: (db) async =>
            SqliteQueueRepository.encryptTickets(db, await cipher),
      );

  Future<void> dispose() async {
    demo.dispose();
    controller.dispose();
    sync.dispose();
    monitor.dispose();
    _client.close();
    _server.stop();
    await _repository.dispose();
    await _db.close();
  }
}
