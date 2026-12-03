import '../../../../core/network/api_client.dart';
import '../../domain/entities/office_status.dart';
import '../../domain/entities/ticket.dart';
import 'wire_format.dart';

/// What changed on the server since a cursor.
class SyncPage {
  const SyncPage({
    required this.cursor,
    required this.oldest,
    required this.serverTime,
    required this.offices,
    required this.tickets,
  });

  /// Pass this as `since` next time to get only newer changes.
  final int cursor;

  /// Where the server's change feed starts. If the cursor asked for is older,
  /// this page is everything, not just changes.
  final int oldest;
  final DateTime serverTime;
  final List<OfficeStatus> offices;
  final List<Ticket> tickets;
}

/// The server's answer to one queued change.
class ChangeResult {
  const ChangeResult({
    required this.id,
    required this.ok,
    this.ticket,
    this.error,
    this.message,
  });

  final String id;
  final bool ok;

  /// The server's version of the ticket: the result when [ok]; when not,
  /// the current state to go back to (if the ticket exists).
  final Ticket? ticket;

  /// Machine-readable reason, e.g. `office_closed`, `too_late`.
  final String? error;

  /// Safe to show.
  final String? message;
}

/// The queue backend's endpoints, typed.
class QueueApi {
  const QueueApi(this.client);

  final ApiClient client;

  /// One request, no retries: is the server there?
  Future<void> health() => client.get('/v1/health', retry: RetryPolicy.none);

  /// Changes after [since] (0 = everything still in a queue today).
  Future<SyncPage> fetchChanges(int since) async {
    final j =
        (await client.get('/v1/sync', query: {'since': '$since'}))!
            as Map<String, Object?>;
    final serverTime = DateTime.fromMillisecondsSinceEpoch(
      (j['t']! as int) * 1000,
    );
    return SyncPage(
      cursor: j['cursor']! as int,
      oldest: j['oldest']! as int,
      serverTime: serverTime,
      offices: [
        for (final o in (j['offices']! as List).cast<Map<String, Object?>>())
          QueueWire.officeFrom(o, syncedAt: serverTime),
      ],
      tickets: [
        for (final t in (j['tickets']! as List).cast<Map<String, Object?>>())
          QueueWire.ticketFrom(t),
      ],
    );
  }

  /// Sends all unsent local changes in one request. One round trip instead
  /// of one per change matters on 2G, where each costs about a second.
  ///
  /// Safe to retry: every change carries its ticket's id, and the server
  /// returns the same result for a change it has already applied.
  ///
  /// Also returns where the server's change feed starts ([SyncPage.oldest]).
  Future<({List<ChangeResult> results, int oldest})> pushChanges(
    List<Ticket> pending,
  ) async {
    final j =
        (await client.post('/v1/changes', {
              'changes': [for (final t in pending) QueueWire.change(t)],
            }, idempotent: true))!
            as Map<String, Object?>;
    final results = [
      for (final r in (j['results']! as List).cast<Map<String, Object?>>())
        ChangeResult(
          id: r['id']! as String,
          ok: r['ok']! as bool,
          ticket: r['ticket'] == null
              ? null
              : QueueWire.ticketFrom(r['ticket']! as Map<String, Object?>),
          error: r['error'] as String?,
          message: r['message'] as String?,
        ),
    ];
    return (results: results, oldest: j['oldest']! as int);
  }
}
