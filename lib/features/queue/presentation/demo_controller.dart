import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/remote/mock_server_host.dart';
import '../data/remote/network_profile.dart';
import '../data/sync/queue_sync_service.dart';
import '../domain/queue_repository.dart';

/// Demo buttons: choose how the mock server's network behaves, and make the
/// queue move on the server. The dashboard only sees the effects after a
/// sync brings them down, exactly as with a real backend.
class DemoController extends ChangeNotifier {
  DemoController({
    required MockServerControls controls,
    required QueueRepository repository,
    required QueueSyncService sync,
    NetworkProfile profile = NetworkProfile.twoG,
    this.liveEvery = const Duration(seconds: 5),
  }) : _controls = controls,
       _repo = repository,
       _sync = sync,
       _profile = profile;

  final MockServerControls _controls;
  final QueueRepository _repo;
  final QueueSyncService _sync;
  final Duration liveEvery;

  NetworkProfile _profile;
  NetworkProfile get profile => _profile;

  Timer? _live;
  bool get live => _live != null;

  Future<void> setProfile(NetworkProfile profile) async {
    await _controls.setNetwork(profile);
    _profile = profile;
    notifyListeners();
    unawaited(_sync.syncNow());
  }

  /// Serves the next customer in the user's line (or Main Branch line A),
  /// then syncs so the change comes down.
  Future<void> nextCustomer() async {
    final mine = await _repo.getMyTickets(activeOnly: true);
    final t = mine.firstOrNull;
    await _controls.advance(
      officeId: t?.officeId ?? 'main',
      serviceCode: t?.serviceCode ?? 'A',
    );
    unawaited(_sync.syncNow());
  }

  void toggleLive() {
    if (_live != null) {
      _live!.cancel();
      _live = null;
    } else {
      _live = Timer.periodic(liveEvery, (_) => nextCustomer());
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _live?.cancel();
    _controls.close();
    super.dispose();
  }
}
