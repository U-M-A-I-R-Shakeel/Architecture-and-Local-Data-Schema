import 'entities/enums.dart';
import 'entities/office_status.dart';
import 'entities/queue_position.dart';
import 'entities/ticket.dart';

/// Thrown when a change would break a queue rule. [message] is safe to show.
class QueueException implements Exception {
  const QueueException(this.message);
  final String message;

  @override
  String toString() => 'QueueException: $message';
}

/// All access to locally stored queue data goes through this interface. The
/// app and the sync code never touch the database directly, so the storage
/// library can change without touching them.
abstract interface class QueueRepository {
  // Change notifications ---------------------------------------------------

  /// Emits after every write that has been committed to storage (tickets,
  /// positions or office status). Screens listen to it and re-read, so they
  /// update the moment local data changes, whoever changed it (the user, a
  /// sync, a background job).
  Stream<void> get changes;

  // Offices ----------------------------------------------------------------

  /// Every office, by name.
  Future<List<OfficeStatus>> getOffices();

  Future<OfficeStatus?> getOfficeStatus(String officeId);

  /// Inserts or replaces office statuses (e.g. after a sync).
  Future<void> saveOfficeStatuses(List<OfficeStatus> statuses);

  // Tickets ----------------------------------------------------------------

  /// Inserts or replaces tickets (e.g. a queue snapshot from the server).
  /// Throws [QueueException] if the user would own two active tickets at the
  /// same office.
  Future<void> saveTickets(List<Ticket> tickets);

  Future<Ticket?> getTicket(String id);

  /// One office's tickets for a day, in line order (service, then number).
  Future<List<Ticket>> getQueue(
    String officeId,
    String serviceDate, {
    Set<TicketStatus>? statuses,
  });

  /// The user's tickets, newest first.
  Future<List<Ticket>> getMyTickets({bool activeOnly = false});

  /// The user's place in line for [ticketId], or `null` if the ticket isn't
  /// waiting.
  Future<QueuePosition?> getMyPosition(String ticketId);

  /// Recalculates `position` for every waiting ticket at an office on a day,
  /// from the tickets stored locally. Call after saving new ticket data.
  Future<void> recomputePositions(
    String officeId,
    String serviceDate, {
    required DateTime now,
  });

  /// Saves a queue update (e.g. from a sync) in one step: office statuses,
  /// tickets, and recalculated positions for every line the tickets are in.
  /// Listeners on [changes] are told once, when it is all saved.
  Future<void> saveQueueUpdate({
    required List<Ticket> tickets,
    List<OfficeStatus> offices = const [],
    required DateTime now,
  });

  // Offline actions --------------------------------------------------------

  /// Takes a ticket while offline. It is saved as `pendingCreate` with no
  /// number and an estimated position until the server confirms it.
  Future<Ticket> requestTicketOffline({
    required String officeId,
    required String serviceCode,
    required DateTime now,
  });

  /// Cancels one of the user's tickets. Synced tickets become
  /// `pendingCancel`; tickets that were never sent are deleted.
  Future<void> cancelMyTicket(String ticketId, {required DateTime now});

  /// Local changes the server hasn't received yet, oldest first.
  Future<List<Ticket>> getPendingChanges();

  /// [getPendingChanges], remembering that they are about to be sent. From
  /// then on the server may have a new ticket even if its answer never
  /// arrives, so [cancelMyTicket] tells the server instead of just deleting.
  Future<List<Ticket>> takeChangesToSend();

  /// Checks that nobody edited the user's tickets in local storage. A ticket
  /// that was edited is no longer trusted: it is sent again, so the server
  /// answers with the real one. One that can't be read at all is removed.
  /// Returns how many were affected.
  Future<int> checkTickets({required DateTime now});

  /// Records that the server accepted a pending change. [assignedNumber] is
  /// the number the server gave a ticket created offline.
  Future<void> markSynced(String ticketId, {int? assignedNumber});

  Future<int> countTickets();

  // Sync with the server ---------------------------------------------------

  /// Merges data received from the server, in one transaction:
  ///
  /// * offices are saved and, with [markOfficesSynced], every office is
  ///   marked as synced at [now] (a completed pull confirms that whatever
  ///   isn't in the update is still current; a push result alone doesn't);
  /// * tickets are saved, except that a ticket with an unsent local change
  ///   keeps that change: the user's intent wins until the server has
  ///   received it. Ids in [confirmedIds] are changes the server has just
  ///   accepted, so the server's version replaces the local one;
  /// * the user's own tickets stay marked as theirs;
  /// * with [replaceAll], [tickets] is everything active on the server, so
  ///   other synced tickets are removed. If the user was waiting with one of
  ///   them today, it is sent again: the server answers with its real state,
  ///   or takes it as new if it lost its data;
  /// * positions are recalculated.
  Future<void> applyServerChanges({
    List<OfficeStatus> offices = const [],
    List<Ticket> tickets = const [],
    Set<String> confirmedIds = const {},
    bool markOfficesSynced = true,
    bool replaceAll = false,
    required DateTime now,
  });

  /// Undoes an optimistic change the server refused. With [serverVersion]
  /// the ticket goes back to what the server says (e.g. a cancel refused
  /// because the ticket was already called); without it the ticket is
  /// removed (e.g. a ticket taken at an office that turned out closed).
  Future<void> rollbackPendingChange(
    String ticketId, {
    Ticket? serverVersion,
    required DateTime now,
  });

  /// Small key/value store for sync bookkeeping, such as the sync cursor.
  Future<String?> readMeta(String key);
  Future<void> writeMeta(String key, String value);

  /// Stops [changes]. Call when the app shuts down.
  Future<void> dispose();
}
