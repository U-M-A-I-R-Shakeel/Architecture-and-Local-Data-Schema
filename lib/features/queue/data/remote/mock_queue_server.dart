import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../domain/entities/enums.dart';
import '../../domain/entities/office_status.dart';
import '../../domain/entities/ticket.dart';
import '../row_mappers.dart';
import '../sample_data_generator.dart';
import 'network_profile.dart';
import 'wire_format.dart';

/// A small JSON server that stands in for the real queue backend.
///
/// It runs on this machine (in the app on a background isolate, or from
/// `tool/mock_server.dart`), keeps its own copy of the queue, and makes the
/// network behave like the chosen [profile]: slow, lossy, or gone.
///
/// API (all JSON, gzip when the client accepts it):
///
/// | Method | Path            | Does |
/// |--------|-----------------|------|
/// | GET    | /v1/health      | Is the server reachable? |
/// | GET    | /v1/sync?since=N| What changed after cursor N (0 = everything active today), plus the new cursor. |
/// | POST   | /v1/changes     | The app's queued changes in one batch (`create`, `cancel`). Safe to retry: a change with an id the server has already applied returns the same result again. |
///
/// Dev endpoints (never slowed down or failed, so demos and tests can always
/// reach them): `GET/POST /v1/dev/network` (profile, scripted faults),
/// `POST /v1/dev/advance` (serve the next customer), `GET /v1/dev/stats`.
class MockQueueServer {
  MockQueueServer._(
    this._http,
    this._clock,
    this._random,
    this.profile,
    this._log,
    SampleQueueData data,
  ) : _oldest = _clock().microsecondsSinceEpoch {
    _cursor = _oldest;
    for (final o in data.offices) {
      _setOffice(o);
    }
    // Before opening time the sample day is later than now. Move its calls
    // back, or customers called from now on would seem to come first.
    final ahead = data.now.difference(_clock());
    for (final t in data.tickets) {
      _setTicket(
        t.copyWith(
          isMine: false,
          position: () => null,
          calledAt: ahead.isNegative ? null : t.calledAt?.subtract(ahead),
        ),
      );
    }
  }

  /// Starts listening on [address] (loopback by default) and [port] (0 picks
  /// a free one). The queue is a day of sample data as seen [clock]()'s time
  /// (or 12:30 outside office hours).
  static Future<MockQueueServer> start({
    int port = 0,
    InternetAddress? address,
    NetworkProfile profile = NetworkProfile.wifi,
    DateTime Function()? clock,
    Random? random,
    int ticketCount = 1000,
    void Function(String line)? log,
    void Function(int port)? onBound,
  }) async {
    final now = (clock ?? DateTime.now)();
    final http = await HttpServer.bind(
      address ?? InternetAddress.loopbackIPv4,
      port,
    );
    onBound?.call(http.port);
    final server = MockQueueServer._(
      http,
      clock ?? DateTime.now,
      random ?? Random(),
      profile,
      log,
      generateSampleQueueData(count: ticketCount, now: _sampleTime(now)),
    );
    http.listen(server._handle);
    return server;
  }

  static DateTime _sampleTime(DateTime now) {
    DateTime at(int h, int m) => DateTime(now.year, now.month, now.day, h, m);
    return now.isAfter(at(9, 5)) && now.isBefore(at(16, 30)) ? now : at(12, 30);
  }

  final HttpServer _http;
  final DateTime Function() _clock;
  final Random _random;
  final void Function(String)? _log;

  /// How the network behaves for every non-dev request.
  NetworkProfile profile;

  /// Faults to apply to the next requests, in order, before random ones:
  /// `503`, `429`, `drop` (connection dropped before the server reads it),
  /// `drop-after` (the server applies the request, then the response is
  /// lost), `hang` (no answer at all).
  final List<String> failNext = [];

  int get port => _http.port;
  Uri get baseUrl => Uri(scheme: 'http', host: '127.0.0.1', port: port);

  /// Requests handled (dev endpoints not counted) and bytes sent in bodies.
  int requestCount = 0;
  int bytesSent = 0;

  final _offices = <String, OfficeStatus>{};
  final _tickets = <String, Ticket>{};
  final _versions = <String, int>{};

  /// The change feed starts here. It is the start time, so cursors from
  /// before a restart (when this server's data was lost) are always older,
  /// and the app knows to download everything again.
  final int _oldest;
  late int _cursor;
  final _hangs = <(Completer<void>, Timer)>{};

  void _setOffice(OfficeStatus o) {
    _offices[o.officeId] = o;
    _versions['o:${o.officeId}'] = ++_cursor;
  }

  void _setTicket(Ticket t) {
    _tickets[t.id] = t;
    _versions['t:${t.id}'] = ++_cursor;
  }

  Future<void> close() async {
    for (final (c, timer) in _hangs.toList()) {
      timer.cancel();
      if (!c.isCompleted) c.complete();
    }
    await _http.close(force: true);
  }

  // Request handling -------------------------------------------------------

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    try {
      if (path.startsWith('/v1/dev/')) {
        final (status, json) = _dev(req.method, path, await _readJson(req));
        await _respond(req, status, json, throttle: false);
        return;
      }
      requestCount++;
      final fault = profile.offline ? 'drop' : _nextFault();
      _log?.call(
        '${req.method} ${req.uri} [${profile.name}]'
        '${fault == null ? '' : ' fault=$fault'}',
      );
      if (fault == 'drop') {
        await _drop(req);
        return;
      }
      await _sleep(_latency());
      if (fault == 'hang') {
        await _hang();
        await _drop(req);
        return;
      }
      if (fault == '503' || fault == '429') {
        await _respond(
          req,
          int.parse(fault!),
          {'error': fault == '503' ? 'unavailable' : 'rate_limited'},
          headers: {'retry-after': fault == '503' ? '1' : '2'},
        );
        return;
      }
      final (status, json) = _route(req.method, req.uri, await _readJson(req));
      if (fault == 'drop-after') {
        await _drop(req);
        return;
      }
      await _respond(req, status, json);
    } catch (e) {
      _log?.call('error handling $path: $e');
      try {
        req.response.statusCode = 500;
        await req.response.close();
      } catch (_) {}
    }
  }

  String? _nextFault() {
    if (failNext.isNotEmpty) return failNext.removeAt(0);
    final r = _random.nextDouble();
    if (r < profile.hangRate) return 'hang';
    if (r < profile.hangRate + profile.failureRate / 2) return '503';
    if (r < profile.hangRate + profile.failureRate) return 'drop';
    return null;
  }

  Duration _latency() {
    final min = profile.minLatency.inMicroseconds;
    final max = profile.maxLatency.inMicroseconds;
    return Duration(
      microseconds: max <= min ? min : min + _random.nextInt(max - min),
    );
  }

  static Future<void> _sleep(Duration d) =>
      d == Duration.zero ? Future.value() : Future.delayed(d);

  /// Waits until [close] or 3 minutes: long past any sane client timeout.
  Future<void> _hang() async {
    final c = Completer<void>();
    final timer = Timer(const Duration(minutes: 3), () {
      if (!c.isCompleted) c.complete();
    });
    final hang = (c, timer);
    _hangs.add(hang);
    await c.future;
    _hangs.remove(hang);
  }

  /// Closes the connection without an answer, like a lost signal. The
  /// client may already have given up and closed it; that's fine.
  static Future<void> _drop(HttpRequest req) async {
    try {
      final socket = await req.response.detachSocket(writeHeaders: false);
      socket.destroy();
    } catch (_) {}
  }

  static Future<Object?> _readJson(HttpRequest req) async {
    final text = await utf8.decoder.bind(req).join();
    return text.isEmpty ? null : jsonDecode(text);
  }

  /// Sends [json], gzipped if the client accepts it, at the profile's speed.
  Future<void> _respond(
    HttpRequest req,
    int status,
    Object? json, {
    Map<String, String> headers = const {},
    bool throttle = true,
  }) async {
    final res = req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json;
    headers.forEach(res.headers.set);
    List<int> bytes = utf8.encode(jsonEncode(json));
    final acceptsGzip =
        (req.headers.value(HttpHeaders.acceptEncodingHeader) ?? '').contains(
          'gzip',
        );
    if (acceptsGzip) {
      bytes = gzip.encode(bytes);
      res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
    }
    res.contentLength = bytes.length;
    final bps = throttle ? profile.bytesPerSecond : null;
    if (bps == null) {
      res.add(bytes);
    } else {
      const chunk = 1024;
      for (var i = 0; i < bytes.length; i += chunk) {
        final part = bytes.sublist(i, min(i + chunk, bytes.length));
        res.add(part);
        await res.flush();
        await _sleep(Duration(microseconds: part.length * 1000000 ~/ bps));
      }
    }
    await res.close();
    if (throttle) bytesSent += bytes.length;
  }

  // API ----------------------------------------------------------------------

  (int, Object?) _route(String method, Uri uri, Object? body) {
    final now = _clock();
    return switch ((method, uri.path)) {
      ('GET', '/v1/health') => (200, {'ok': true, 't': _secs(now)}),
      ('GET', '/v1/sync') => (
        200,
        _sync(int.tryParse(uri.queryParameters['since'] ?? '') ?? 0, now),
      ),
      ('POST', '/v1/changes') => (200, _changes(body, now)),
      _ => (404, {'error': 'not_found'}),
    };
  }

  static int _secs(DateTime d) => d.millisecondsSinceEpoch ~/ 1000;

  Map<String, Object?> _sync(int since, DateTime now) {
    final full = since < _oldest;
    bool changed(String key) => (_versions[key] ?? 0) > since;
    return {
      'cursor': _cursor,
      'oldest': _oldest,
      't': _secs(now),
      'offices': [
        for (final o in _offices.values)
          if (changed('o:${o.officeId}')) QueueWire.office(o),
      ],
      'tickets': [
        for (final t in _tickets.values)
          // A first sync only needs tickets still in a queue; later syncs
          // also need tickets that just finished, to drop them from lines.
          if (changed('t:${t.id}') && (!full || t.status.isActive))
            QueueWire.ticket(t),
      ],
    };
  }

  Map<String, Object?> _changes(Object? body, DateTime now) {
    final changes = (body as Map?)?['changes'] as List? ?? const [];
    return {
      'results': [
        for (final c in changes.cast<Map<String, Object?>>())
          switch (c['op']) {
            'create' => _create(c, now),
            'cancel' => _cancel(c['id']! as String, now),
            _ => _fail(c['id'] as String?, 'bad_op', 'Unknown change.'),
          },
      ],
      'oldest': _oldest,
    };
  }

  static Map<String, Object?> _ok(Ticket t) => {
    'id': t.id,
    'ok': true,
    'ticket': QueueWire.ticket(t),
  };

  static Map<String, Object?> _fail(
    String? id,
    String error,
    String message, [
    Ticket? ticket,
  ]) => {
    'id': id,
    'ok': false,
    'error': error,
    'message': message,
    if (ticket != null) 'ticket': QueueWire.ticket(ticket),
  };

  Map<String, Object?> _create(Map<String, Object?> c, DateTime now) {
    final id = c['id']! as String;
    // Already applied (the app retried after losing our answer): same result.
    if (_tickets[id] case final existing?) return _ok(existing);
    final office = _offices[c['o']];
    if (office == null) {
      return _fail(id, 'unknown_office', 'That office does not exist.');
    }
    if (!office.isOpen) {
      return _fail(id, 'office_closed', '${office.name} is closed.');
    }
    final day = RowMappers.date(now);
    final service = c['s']! as String;
    final last = _tickets.values
        .where(
          (t) =>
              t.officeId == office.officeId &&
              t.serviceDate == day &&
              t.serviceCode == service,
        )
        .map((t) => t.number ?? 0)
        .fold(0, max);
    final ticket = Ticket(
      id: id,
      officeId: office.officeId,
      serviceCode: service,
      number: last + 1,
      serviceDate: day,
      status: TicketStatus.waiting,
      issuedAt: now,
      updatedAt: now,
    );
    _setTicket(ticket);
    _refreshOffice(office.officeId, now);
    return _ok(ticket);
  }

  Map<String, Object?> _cancel(String id, DateTime now) {
    final t = _tickets[id];
    if (t == null) return _fail(id, 'not_found', 'That ticket does not exist.');
    if (t.status == TicketStatus.cancelled) return _ok(t);
    if (t.status != TicketStatus.waiting) {
      return _fail(
        id,
        'too_late',
        'Your ticket was already called, so it can no longer be cancelled.',
        t,
      );
    }
    final cancelled = t.copyWith(
      status: TicketStatus.cancelled,
      updatedAt: now,
    );
    _setTicket(cancelled);
    _refreshOffice(t.officeId, now);
    return _ok(cancelled);
  }

  /// Recounts an office's waiting tickets and who is being served.
  void _refreshOffice(String officeId, DateTime now) {
    final office = _offices[officeId]!;
    final day = RowMappers.date(now);
    final today = _tickets.values.where(
      (t) => t.officeId == officeId && t.serviceDate == day,
    );
    final called =
        today
            .where(
              (t) =>
                  t.status == TicketStatus.called ||
                  t.status == TicketStatus.serving,
            )
            .toList()
          ..sort((a, b) => b.calledAt!.compareTo(a.calledAt!));
    _setOffice(
      office.copyWith(
        waitingCount: today
            .where((t) => t.status == TicketStatus.waiting)
            .length,
        nowServing: () =>
            called.isEmpty ? office.nowServing : called.first.code,
        updatedAt: now,
      ),
    );
  }

  /// One customer served in a line: being-served finishes, called reaches
  /// the counter, and the next waiting ticket is called.
  Ticket? advance({String officeId = 'main', String serviceCode = 'A'}) {
    final now = _clock();
    final office = _offices[officeId];
    if (office == null || !office.isOpen) return null;
    final day = RowMappers.date(now);
    final line =
        _tickets.values
            .where(
              (t) =>
                  t.officeId == officeId &&
                  t.serviceDate == day &&
                  t.serviceCode == serviceCode,
            )
            .toList()
          ..sort((a, b) => (a.number ?? 0).compareTo(b.number ?? 0));
    for (final t in line) {
      if (t.status == TicketStatus.serving) {
        _setTicket(
          t.copyWith(
            status: TicketStatus.completed,
            completedAt: now,
            updatedAt: now,
          ),
        );
      } else if (t.status == TicketStatus.called) {
        _setTicket(t.copyWith(status: TicketStatus.serving, updatedAt: now));
      }
    }
    final next = line
        .where((t) => t.status == TicketStatus.waiting)
        .firstOrNull;
    Ticket? called;
    if (next != null) {
      called = next.copyWith(
        status: TicketStatus.called,
        calledAt: now,
        counter: 1 + _random.nextInt(max(1, office.countersOpen)),
        updatedAt: now,
      );
      _setTicket(called);
    }
    _refreshOffice(officeId, now);
    return called;
  }

  (int, Object?) _dev(String method, String path, Object? body) {
    final b = body is Map ? body : const {};
    switch ((method, path)) {
      case ('GET', '/v1/dev/network'):
        return (200, {'profile': profile.name, 'failNext': failNext});
      case ('POST', '/v1/dev/network'):
        if (b['profile'] case final String name) {
          profile = NetworkProfile.byName(name);
        }
        if (b['failNext'] case final List faults) {
          failNext
            ..clear()
            ..addAll(faults.cast<String>());
        }
        _log?.call('network profile: ${profile.name}');
        return (200, {'profile': profile.name, 'failNext': failNext});
      case ('POST', '/v1/dev/advance'):
        final called = advance(
          officeId: b['o'] as String? ?? 'main',
          serviceCode: b['s'] as String? ?? 'A',
        );
        return (200, {'called': called?.code, 'cursor': _cursor});
      case ('GET', '/v1/dev/stats'):
        return (
          200,
          {
            'requests': requestCount,
            'bytesSent': bytesSent,
            'cursor': _cursor,
            'tickets': _tickets.length,
          },
        );
    }
    return (404, {'error': 'not_found'});
  }
}
