import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'core/database/queue_database.dart';
import 'core/network/api_client.dart';
import 'core/network/network_monitor.dart';
import 'features/queue/data/remote/mock_server_host.dart';
import 'features/queue/data/remote/network_profile.dart';
import 'features/queue/data/remote/queue_api.dart';
import 'features/queue/data/sqlite_queue_repository.dart';
import 'features/queue/data/sync/queue_sync_service.dart';
import 'features/queue/domain/queue_repository.dart';
import 'features/queue/presentation/dashboard_controller.dart';
import 'features/queue/presentation/demo_controller.dart';
import 'features/queue/presentation/queue_dashboard_screen.dart';

/// The network the demo starts on. 2G, because that's what the app must
/// survive; switch it from the network button in the app bar.
const _startProfile = NetworkProfile.twoG;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final db = await QueueDatabase.open(
    databaseFactory,
    p.join(await getDatabasesPath(), QueueDatabase.fileName),
  );
  final repository = SqliteQueueRepository(db);

  // The "backend": a local JSON server on its own isolate.
  final server = await MockServerHost.start(profile: _startProfile);

  final monitor = NetworkMonitor();
  final api = QueueApi(ApiClient(baseUrl: server.baseUrl, monitor: monitor));
  monitor.probe = api.health;
  final sync = QueueSyncService(
    repository: repository,
    api: api,
    monitor: monitor,
  );

  // First launch: nothing stored yet, so wait for the first sync (the screen
  // shows its loading state meanwhile). Later launches show stored data at
  // once and sync in the background.
  final firstLaunch = await repository.countTickets() == 0;
  final firstSync = sync.start();
  final ready = firstLaunch ? firstSync : null;

  runApp(
    QueueApp(
      repository: repository,
      sync: sync,
      monitor: monitor,
      controls: MockServerControls(server.baseUrl),
      ready: ready,
    ),
  );
}

class QueueApp extends StatefulWidget {
  const QueueApp({
    super.key,
    required this.repository,
    required this.sync,
    required this.monitor,
    required this.controls,
    this.ready,
  });

  final QueueRepository repository;
  final QueueSyncService sync;
  final NetworkMonitor monitor;
  final MockServerControls controls;
  final Future<void>? ready;

  @override
  State<QueueApp> createState() => _QueueAppState();
}

class _QueueAppState extends State<QueueApp> {
  late final controller = DashboardController(
    repository: widget.repository,
    ready: widget.ready,
  )..start();
  late final demo = DemoController(
    controls: widget.controls,
    repository: widget.repository,
    sync: widget.sync,
    profile: _startProfile,
  );

  @override
  void dispose() {
    demo.dispose();
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Queue',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
    darkTheme: ThemeData(
      colorSchemeSeed: Colors.indigo,
      brightness: Brightness.dark,
      useMaterial3: true,
    ),
    home: QueueDashboardScreen(
      controller: controller,
      sync: widget.sync,
      monitor: widget.monitor,
      demo: demo,
    ),
  );
}
