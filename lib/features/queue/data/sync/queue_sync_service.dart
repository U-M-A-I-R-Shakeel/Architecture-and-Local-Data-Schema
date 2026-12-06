import 'dart:async';
import 'dart:developer' as developer;
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../../../core/network/api_client.dart';
import '../../../../core/network/network_monitor.dart';
import '../../domain/entities/enums.dart';
import '../../domain/queue_repository.dart';
import '../remote/queue_api.dart';
import 'sync_status.dart';

/// Keeps local storage and the server in step, in the background.
///
/// **Optimistic updates.** The app never waits for the network: taking or
/// cancelling a ticket is saved locally at once (marked as not yet sent) and
/// the screen shows it immediately. This service then sends it. When the
/// server accepts, the ticket gets its real number; when the server refuses
/// (e.g. the office closed), the change is undone and a [SyncNotice] says
/// why.
///
/// **One sync** = send all unsent changes in one request, then download what
/// changed since the last sync (a cursor kept in local storage). Each
/// request has its own timeouts and retries with backoff ([ApiClient]).
///
/// **When it runs:** soon after any local change, every [interval] while
/// online, at once when the connection comes back, and on request. After a
/// failed sync the next one waits longer each time (exponential backoff,
/// up to [maxInterval]), so a dead connection isn't hammered.
class QueueSyncService {
  QueueSyncService({
    required QueueRepository repository,
    required QueueApi api,
    NetworkMonitor? monitor,
    DateTime Function()? clock,
    this.interval = const Duration(seconds: 20),
    this.maxInterval = const Duration(minutes: 2),
    this.changeDebounce = const Duration(milliseconds: 300),
  }) : _repo = repository,
       _api = api,
       _monitor = monitor,
       _clock = clock ?? DateTime.now;

  final QueueRepository _repo;
  final QueueApi _api;
  final NetworkMonitor? _monitor;
  final DateTime Function() _clock;

  final Duration interval;
  final Duration maxInterval;

  /// Waits this long after a local change before sending, so a burst of
  /// changes goes in one request.
  final Duration changeDebounce;

  static const cursorKey = 'sync_cursor';

  final status = ValueNotifier(const SyncStatus());
  final _notices = StreamController<SyncNotice>.broadcast();
  Stream<SyncNotice> get notices => _notices.stream;

  final _subs = <StreamSubscription<Object?>>[];
  Timer? _timer;
  Timer? _debounce;
  Future<void>? _running;
  bool _again = false;
  int _failures = 0;
  bool _disposed = false;

  /// Starts syncing in the background. Completes after the first sync.
  Future<void> start() {
    _subs
      ..add(_repo.changes.listen((_) => _onLocalChange()))
      ..add(_api.client.retries.listen(_onRetry));
    if (_monitor case final m?) {
      _subs.add(m.onBackOnline.listen((_) => syncNow()));
      m.addListener(_onNetworkChange);
    }
    return syncNow();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _debounce?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _monitor?.removeListener(_onNetworkChange);
    _notices.close();
    status.dispose();
  }

  void _set(SyncStatus s) {
    if (!_disposed) status.value = s;
  }

  void _onNetworkChange() {
    final m = _monitor!;
    if (m.offlineMode && status.value.phase != SyncPhase.offlineMode) {
      _set(status.value.copyWith(phase: SyncPhase.offlineMode));
    }
  }

  void _onRetry(RetryEvent e) {
    if (_running == null) return;
    _set(
      status.value.copyWith(
        phase: SyncPhase.syncing,
        retryAttempt: () => e.attempt,
        retryMax: () => e.maxAttempts,
        message: () => e.error.message,
      ),
    );
  }

  Future<void> _onLocalChange() async {
    if (_disposed) return;
    final pending = (await _repo.getPendingChanges()).length;
    if (_disposed) return;
    if (pending != status.value.pending) {
      _set(status.value.copyWith(pending: pending));
    }
    if (pending == 0) return;
    _debounce?.cancel();
    _debounce = Timer(changeDebounce, syncNow);
  }

  /// Syncs now. If a sync is already running, one more runs after it (so a
  /// change made mid-sync is not missed). Never throws: the outcome is in
  /// [status].
  Future<void> syncNow() {
    if (_running != null) {
      _again = true;
      return _running!;
    }
    return _running = _loop().whenComplete(() => _running = null);
  }

  Future<void> _loop() async {
    do {
      _again = false;
      await _syncOnce();
    } while (_again && !_disposed);
  }

  Future<void> _syncOnce() async {
    _timer?.cancel();
    if (_disposed) return;
    if (_monitor?.offlineMode ?? false) {
      final pending = (await _repo.getPendingChanges()).length;
      _set(
        status.value.copyWith(phase: SyncPhase.offlineMode, pending: pending),
      );
      return; // no timer: switching Offline mode off syncs again
    }

    final started = Stopwatch()..start();
    final logs = <RequestLog>[];
    final logSub = _api.client.exchanges.listen(logs.add);
    var changesSent = 0;
    var fullSync = false;
    var ticketsReceived = 0, officesReceived = 0;
    _set(
      status.value.copyWith(
        phase: SyncPhase.syncing,
        retryAttempt: () => null,
        retryMax: () => null,
        nextRetryAt: () => null,
      ),
    );

    try {
      // 1. Send unsent changes; apply what the server says right away, so
      //    the screen shows the real ticket number before the download.
      final cursor = int.tryParse(await _repo.readMeta(cursorKey) ?? '') ?? 0;
      await _repo.checkTickets(now: _clock());
      final pending = await _repo.takeChangesToSend();
      var resend = false;
      var results = const <ChangeResult>[];
      if (pending.isNotEmpty) {
        changesSent = pending.length;
        final push = await _api.pushChanges(pending);
        if (cursor < push.oldest) {
          // The server restarted: its answers may clash with the old data
          // here. Download everything first, then send again (it's safe to).
          resend = true;
        } else {
          results = push.results;
        }
      }
      if (results.isNotEmpty) {
        final accepted = results.where((r) => r.ok && r.ticket != null);
        await _repo.applyServerChanges(
          tickets: [for (final r in accepted) r.ticket!],
          confirmedIds: {for (final r in accepted) r.id},
          markOfficesSynced: false,
          now: _clock(),
        );
        for (final r in results.where((r) => !r.ok)) {
          final local = await _repo.getTicket(r.id);
          await _repo.rollbackPendingChange(
            r.id,
            serverVersion: r.ticket,
            now: _clock(),
          );
          // Cancelled before the server ever got the ticket: nothing to undo.
          if (local == null ||
              (local.syncState == SyncState.pendingCancel &&
                  r.ticket == null)) {
            continue;
          }
          final what = local.syncState == SyncState.pendingCreate
              ? 'Your new ticket was removed'
              : 'Your cancel was undone';
          _notices.add(SyncNotice('${r.message ?? 'Refused.'} $what.'));
        }
      }

      // 2. Download what changed since last time.
      final page = await _api.fetchChanges(cursor);
      fullSync = cursor < page.oldest;
      ticketsReceived = page.tickets.length;
      officesReceived = page.offices.length;
      await _repo.applyServerChanges(
        offices: page.offices,
        tickets: page.tickets,
        replaceAll: fullSync,
        now: _clock(),
      );
      await _repo.writeMeta(cursorKey, '${page.cursor}');
      if (resend) _again = true;

      _failures = 0;
      final payload = _payload(
        logs,
        started,
        changesSent: changesSent,
        ticketsReceived: ticketsReceived,
        officesReceived: officesReceived,
        fullSync: fullSync,
      );
      developer.log(payload.toString(), name: 'queue.sync');
      _set(
        SyncStatus(
          phase: SyncPhase.upToDate,
          pending: (await _repo.getPendingChanges()).length,
          lastSuccess: _clock(),
          lastPayload: payload,
        ),
      );
    } on ApiException catch (e) {
      _failures++;
      final payload = _payload(
        logs,
        started,
        changesSent: changesSent,
        ticketsReceived: ticketsReceived,
        officesReceived: officesReceived,
        fullSync: fullSync,
      );
      developer.log('sync failed: $e; $payload', name: 'queue.sync');
      _set(
        status.value.copyWith(
          phase:
              e.kind == ApiErrorKind.offline || e.kind == ApiErrorKind.timeout
              ? SyncPhase.offline
              : SyncPhase.error,
          pending: (await _repo.getPendingChanges()).length,
          message: () => e.message,
          retryAttempt: () => null,
          retryMax: () => null,
        ),
      );
    } catch (e) {
      // Not a network problem (e.g. local storage). Still retried later.
      _failures++;
      developer.log('sync failed: $e', name: 'queue.sync', error: e);
      _set(
        status.value.copyWith(
          phase: SyncPhase.error,
          message: () => 'Sync failed: $e',
          retryAttempt: () => null,
          retryMax: () => null,
        ),
      );
    } finally {
      await logSub.cancel();
    }
    _scheduleNext();
  }

  /// Next automatic sync: [interval] after a success; after failures,
  /// interval × 2, × 4 ... up to [maxInterval].
  void _scheduleNext() {
    if (_disposed) return;
    final wait = _failures == 0
        ? interval
        : Duration(
            microseconds: min(
              interval.inMicroseconds * (1 << min(_failures, 10)),
              maxInterval.inMicroseconds,
            ),
          );
    _timer?.cancel();
    _timer = Timer(wait, syncNow);
    if (_failures > 0) {
      _set(status.value.copyWith(nextRetryAt: () => _clock().add(wait)));
    }
  }

  static SyncPayload _payload(
    List<RequestLog> logs,
    Stopwatch started, {
    required int changesSent,
    required int ticketsReceived,
    required int officesReceived,
    required bool fullSync,
  }) => SyncPayload(
    requests: logs.length,
    requestBytes: logs.fold(0, (s, l) => s + l.requestBytes),
    wireBytes: logs.fold(0, (s, l) => s + l.wireBytes),
    bodyBytes: logs.fold(0, (s, l) => s + l.bodyBytes),
    duration: started.elapsed,
    ticketsReceived: ticketsReceived,
    officesReceived: officesReceived,
    changesSent: changesSent,
    fullSync: fullSync,
  );
}
