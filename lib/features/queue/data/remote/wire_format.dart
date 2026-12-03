import '../../domain/entities/enums.dart';
import '../../domain/entities/office_status.dart';
import '../../domain/entities/ticket.dart';

/// The JSON shape the mock server and the app exchange.
///
/// Built for a 2G connection, where every byte costs time: short keys,
/// times as whole seconds since the epoch instead of ISO strings, and
/// nothing sent that is empty or only matters on the device (position,
/// "mine", sync state). Shared by both sides, so they can't drift apart.
abstract final class QueueWire {
  static int _s(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;
  static DateTime _t(Object? v) =>
      DateTime.fromMillisecondsSinceEpoch((v! as int) * 1000);
  static DateTime? _tOrNull(Object? v) => v == null ? null : _t(v);

  static Map<String, Object?> ticket(Ticket t) => {
    'id': t.id,
    'o': t.officeId,
    's': t.serviceCode,
    'n': ?t.number,
    'd': t.serviceDate,
    'st': t.status.dbValue,
    'i': _s(t.issuedAt),
    if (t.calledAt case final c?) 'ca': _s(c),
    if (t.completedAt case final c?) 'co': _s(c),
    'k': ?t.counter,
    'u': _s(t.updatedAt),
  };

  static Ticket ticketFrom(Map<String, Object?> j) => Ticket(
    id: j['id']! as String,
    officeId: j['o']! as String,
    serviceCode: j['s']! as String,
    number: j['n'] as int?,
    serviceDate: j['d']! as String,
    status: TicketStatus.fromDb(j['st']! as String),
    issuedAt: _t(j['i']),
    calledAt: _tOrNull(j['ca']),
    completedAt: _tOrNull(j['co']),
    counter: j['k'] as int?,
    updatedAt: _t(j['u']),
  );

  static Map<String, Object?> office(OfficeStatus o) => {
    'id': o.officeId,
    'nm': o.name,
    'op': o.isOpen,
    'oa': o.opensAt,
    'cl': o.closesAt,
    'ns': ?o.nowServing,
    'w': o.waitingCount,
    'k': o.countersOpen,
    'av': o.averageServiceMinutes,
    'u': _s(o.updatedAt),
  };

  /// [syncedAt] is when this device received it; the server doesn't know.
  static OfficeStatus officeFrom(
    Map<String, Object?> j, {
    required DateTime syncedAt,
  }) => OfficeStatus(
    officeId: j['id']! as String,
    name: j['nm']! as String,
    isOpen: j['op']! as bool,
    opensAt: j['oa']! as String,
    closesAt: j['cl']! as String,
    nowServing: j['ns'] as String?,
    waitingCount: j['w']! as int,
    countersOpen: j['k']! as int,
    averageServiceMinutes: j['av']! as int,
    updatedAt: _t(j['u']),
    syncedAt: syncedAt,
  );

  /// A local change for the server: `create` or `cancel`.
  static Map<String, Object?> change(Ticket t) =>
      t.syncState == SyncState.pendingCreate
      ? {
          'op': 'create',
          'id': t.id,
          'o': t.officeId,
          's': t.serviceCode,
          'i': _s(t.issuedAt),
        }
      : {'op': 'cancel', 'id': t.id};
}
