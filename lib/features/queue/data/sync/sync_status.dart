/// What the sync is doing, for the status banner.
enum SyncPhase {
  /// Never synced yet.
  idle,

  /// Talking to the server.
  syncing,

  /// The last sync worked.
  upToDate,

  /// The server can't be reached; changes wait on the phone.
  offline,

  /// The user switched Offline mode on.
  offlineMode,

  /// The server answered with an error; will try again.
  error,
}

/// Size and timing of one sync (all its requests, retries included).
class SyncPayload {
  const SyncPayload({
    required this.requests,
    required this.requestBytes,
    required this.wireBytes,
    required this.bodyBytes,
    required this.duration,
    required this.ticketsReceived,
    required this.officesReceived,
    required this.changesSent,
    required this.fullSync,
  });

  /// HTTP attempts, retries included.
  final int requests;

  /// Bytes sent (request bodies).
  final int requestBytes;

  /// Bytes received over the network (gzipped).
  final int wireBytes;

  /// The same responses unzipped: the JSON itself.
  final int bodyBytes;
  final Duration duration;
  final int ticketsReceived;
  final int officesReceived;
  final int changesSent;

  /// A first sync (everything) rather than only what changed.
  final bool fullSync;

  @override
  String toString() =>
      '${fullSync ? 'full' : 'delta'} sync: $requests request(s), '
      'sent ${formatBytes(requestBytes)}, '
      'received ${formatBytes(wireBytes)} '
      '(${formatBytes(bodyBytes)} unzipped), '
      '$changesSent change(s) up, $officesReceived office(s) and '
      '$ticketsReceived ticket(s) down, ${duration.inMilliseconds} ms';
}

String formatBytes(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KB'
    : '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';

class SyncStatus {
  const SyncStatus({
    this.phase = SyncPhase.idle,
    this.pending = 0,
    this.lastSuccess,
    this.message,
    this.retryAttempt,
    this.retryMax,
    this.nextRetryAt,
    this.lastPayload,
  });

  final SyncPhase phase;

  /// Local changes not yet accepted by the server.
  final int pending;
  final DateTime? lastSuccess;

  /// Why the last sync failed, if it did.
  final String? message;

  /// While retrying a request: attempt that failed, out of how many.
  final int? retryAttempt, retryMax;

  /// When the next automatic sync will run after a failure.
  final DateTime? nextRetryAt;

  /// The last completed sync's size and time.
  final SyncPayload? lastPayload;

  SyncStatus copyWith({
    SyncPhase? phase,
    int? pending,
    DateTime? lastSuccess,
    String? Function()? message,
    int? Function()? retryAttempt,
    int? Function()? retryMax,
    DateTime? Function()? nextRetryAt,
    SyncPayload? lastPayload,
  }) => SyncStatus(
    phase: phase ?? this.phase,
    pending: pending ?? this.pending,
    lastSuccess: lastSuccess ?? this.lastSuccess,
    message: message == null ? this.message : message(),
    retryAttempt: retryAttempt == null ? this.retryAttempt : retryAttempt(),
    retryMax: retryMax == null ? this.retryMax : retryMax(),
    nextRetryAt: nextRetryAt == null ? this.nextRetryAt : nextRetryAt(),
    lastPayload: lastPayload ?? this.lastPayload,
  );
}

/// Something the user should be told about, e.g. a change the server
/// refused and that was undone.
class SyncNotice {
  const SyncNotice(this.message);
  final String message;
}
