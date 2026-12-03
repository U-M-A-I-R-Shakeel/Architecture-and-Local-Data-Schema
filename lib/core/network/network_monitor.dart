import 'dart:async';

import 'package:flutter/foundation.dart';

/// Whether the server could be reached last time we tried.
enum Reachability { unknown, online, offline }

/// Knows whether the app is online, and lets the user switch to Offline mode.
///
/// * **Offline mode** is the user's switch. While it's on, the API client
///   sends nothing at all (like airplane mode for this app), and the app
///   runs entirely from local storage.
/// * **Reachability** is learned from real requests: the [ApiClient] reports
///   every success and every connection failure here. Once the server is
///   unreachable, the monitor checks again with [probe] at growing intervals
///   (2 s, 4 s, 8 s ... up to [maxProbeDelay]), so a dead connection costs
///   almost nothing, and [onBackOnline] fires the moment it answers again.
class NetworkMonitor extends ChangeNotifier {
  NetworkMonitor({
    this.minProbeDelay = const Duration(seconds: 2),
    this.maxProbeDelay = const Duration(seconds: 60),
  });

  final Duration minProbeDelay;
  final Duration maxProbeDelay;

  /// A cheap request that throws if the server can't be reached, e.g.
  /// `GET /v1/health`. Set once the API client exists.
  Future<void> Function()? probe;

  bool _offlineMode = false;
  Reachability _reachability = Reachability.unknown;
  Timer? _probeTimer;
  int _failedProbes = 0;
  DateTime? _nextProbeAt;
  final _backOnline = StreamController<void>.broadcast();

  bool get offlineMode => _offlineMode;
  Reachability get reachability => _reachability;

  /// Requests are allowed and the server answered last time.
  bool get isOnline => !_offlineMode && _reachability != Reachability.offline;

  /// When the next reachability check will run, while offline.
  DateTime? get nextProbeAt => _nextProbeAt;

  /// Fires when the server answers again after being unreachable, or when
  /// Offline mode is switched off.
  Stream<void> get onBackOnline => _backOnline.stream;

  set offlineMode(bool on) {
    if (on == _offlineMode) return;
    _offlineMode = on;
    _stopProbing();
    if (on) {
      _reachability = Reachability.unknown;
    } else {
      _failedProbes = 0;
      if (!_backOnline.isClosed) _backOnline.add(null);
    }
    notifyListeners();
  }

  /// The server answered.
  void reportReachable() {
    _stopProbing();
    _failedProbes = 0;
    if (_reachability == Reachability.online) return;
    final wasOffline = _reachability == Reachability.offline;
    _reachability = Reachability.online;
    notifyListeners();
    if (wasOffline && !_backOnline.isClosed) _backOnline.add(null);
  }

  /// A request couldn't reach the server (no connection or no answer).
  void reportUnreachable() {
    if (_offlineMode) return;
    if (_reachability != Reachability.offline) {
      _reachability = Reachability.offline;
      notifyListeners();
    }
    _scheduleProbe();
  }

  /// Checks now instead of waiting for the next scheduled check.
  Future<void> checkNow() async {
    _stopProbing();
    await _probeOnce();
  }

  void _scheduleProbe() {
    if (_probeTimer?.isActive ?? false) return;
    final delay = minProbeDelay * (1 << _failedProbes.clamp(0, 10));
    final capped = delay > maxProbeDelay ? maxProbeDelay : delay;
    _failedProbes++;
    _nextProbeAt = DateTime.now().add(capped);
    _probeTimer = Timer(capped, _probeOnce);
    notifyListeners();
  }

  Future<void> _probeOnce() async {
    _nextProbeAt = null;
    final check = probe;
    if (_offlineMode || check == null) return;
    try {
      await check(); // the API client reports the outcome
    } catch (_) {
      if (_reachability == Reachability.offline) _scheduleProbe();
    }
  }

  void _stopProbing() {
    _probeTimer?.cancel();
    _probeTimer = null;
    _nextProbeAt = null;
  }

  @override
  void dispose() {
    _stopProbing();
    _backOnline.close();
    super.dispose();
  }
}
