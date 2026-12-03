import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'network_monitor.dart';

/// Why a request failed.
enum ApiErrorKind {
  /// No connection: refused, dropped, or Offline mode is on.
  offline,

  /// No complete answer in time.
  timeout,

  /// The server failed (5xx).
  server,

  /// The server asked us to slow down (429).
  rateLimited,

  /// The request itself was wrong (other 4xx). Retrying won't help.
  client,

  /// The answer wasn't valid JSON.
  badResponse,
}

class ApiException implements Exception {
  const ApiException(
    this.kind,
    this.message, {
    this.statusCode,
    this.retryAfter,
  });

  final ApiErrorKind kind;

  /// Safe to show.
  final String message;
  final int? statusCode;

  /// How long the server asked us to wait (`Retry-After`).
  final Duration? retryAfter;

  /// Worth trying again: the problem is the connection or a busy server,
  /// not the request.
  bool get isRetryable => switch (kind) {
    ApiErrorKind.offline ||
    ApiErrorKind.timeout ||
    ApiErrorKind.server ||
    ApiErrorKind.rateLimited => true,
    ApiErrorKind.client || ApiErrorKind.badResponse => false,
  };

  @override
  String toString() =>
      'ApiException(${kind.name}${statusCode == null ? '' : ' $statusCode'}: '
      '$message)';
}

/// Exponential backoff: after failed attempt n, wait about
/// `baseDelay × 2^(n-1)`, capped at [maxDelay].
///
/// "Equal jitter": half of that wait is fixed and half random, so waits
/// still clearly grow (1 s, 2 s, 4 s, ...) but many phones that lost the
/// network together don't all retry in the same instant.
class RetryPolicy {
  const RetryPolicy({
    this.maxAttempts = 4,
    this.baseDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 16),
  });

  final int maxAttempts;
  final Duration baseDelay;
  final Duration maxDelay;

  /// No retries (e.g. a quick "are we online?" check).
  static const none = RetryPolicy(maxAttempts: 1);

  Duration backoff(int failedAttempts, Random random) {
    final exp = baseDelay * pow(2, failedAttempts - 1);
    final cap = exp > maxDelay ? maxDelay : exp;
    final half = cap.inMicroseconds ~/ 2;
    return Duration(microseconds: half + random.nextInt(half + 1));
  }
}

/// Time limits for one attempt, tuned for 2G.
///
/// On 2G a round trip is about a second and a full first sync (~10 KB
/// gzipped) takes 2-3 s at 5 KB/s. 30 s is generous for that, yet stops a
/// request that will never answer from holding things up for minutes.
class NetworkTimeouts {
  const NetworkTimeouts({
    this.connect = const Duration(seconds: 10),
    this.response = const Duration(seconds: 30),
  });

  /// To open the connection.
  final Duration connect;

  /// For the whole attempt: send, wait, and download the answer.
  final Duration response;
}

/// One attempt, as logged: what was sent and received, and how long it took.
class RequestLog {
  const RequestLog({
    required this.method,
    required this.path,
    required this.attempt,
    required this.requestBytes,
    required this.wireBytes,
    required this.bodyBytes,
    required this.duration,
    this.statusCode,
    this.error,
  });

  final String method;
  final String path;
  final int attempt;

  /// Request body size.
  final int requestBytes;

  /// Response bytes actually downloaded (gzipped if the server gzipped).
  final int wireBytes;

  /// Response size after unzipping, i.e. the JSON itself.
  final int bodyBytes;
  final Duration duration;
  final int? statusCode;
  final ApiException? error;

  bool get ok => error == null;

  @override
  String toString() =>
      '$method $path #$attempt → ${statusCode ?? error?.kind.name} '
      'sent ${requestBytes}B, received ${wireBytes}B '
      '(${bodyBytes}B unzipped) in ${duration.inMilliseconds}ms'
      '${error == null ? '' : ' (${error!.message})'}';
}

/// About to wait and retry.
class RetryEvent {
  const RetryEvent(this.attempt, this.maxAttempts, this.error, this.delay);
  final int attempt;
  final int maxAttempts;
  final ApiException error;
  final Duration delay;
}

/// JSON over HTTP with timeouts, retries and exponential backoff.
///
/// * Every attempt has a deadline ([NetworkTimeouts]); a request that never
///   answers is aborted.
/// * Failures that may pass (no connection, timeout, 5xx, 429) are retried
///   with [RetryPolicy] backoff, waiting longer if the server sends
///   `Retry-After`. A POST is only retried when the caller marks it
///   `idempotent` (safe to apply twice).
/// * Responses are requested gzipped. Each attempt's sizes and time are
///   logged ([exchanges], and `dart:developer` log "queue.network").
/// * Large responses are unzipped and parsed on a background isolate.
/// * With a [monitor], nothing is sent while Offline mode is on, and every
///   outcome tells the monitor whether the server is reachable.
class ApiClient {
  ApiClient({
    required this.baseUrl,
    this.retry = const RetryPolicy(),
    this.timeouts = const NetworkTimeouts(),
    this.monitor,
    HttpClient? httpClient,
    Random? random,
    Future<void> Function(Duration)? sleep,
  }) : _http = httpClient ?? HttpClient(),
       _random = random ?? Random(),
       _sleep = sleep ?? Future.delayed {
    _http
      ..connectionTimeout = timeouts.connect
      ..idleTimeout = const Duration(seconds: 15)
      // Unzip ourselves, to measure what really crossed the network.
      ..autoUncompress = false;
  }

  final Uri baseUrl;
  final RetryPolicy retry;
  final NetworkTimeouts timeouts;
  final NetworkMonitor? monitor;
  final HttpClient _http;
  final Random _random;
  final Future<void> Function(Duration) _sleep;

  final _exchanges = StreamController<RequestLog>.broadcast();
  final _retries = StreamController<RetryEvent>.broadcast();

  /// Every attempt, successful or not.
  Stream<RequestLog> get exchanges => _exchanges.stream;

  /// Every wait before a retry.
  Stream<RetryEvent> get retries => _retries.stream;

  /// Responses bigger than this are unzipped and parsed off the UI thread.
  static const backgroundDecodeBytes = 16 * 1024;

  Future<Object?> get(
    String path, {
    Map<String, String>? query,
    RetryPolicy? retry,
  }) => _send('GET', path, query: query, retry: retry ?? this.retry);

  /// [idempotent]: the server handles a repeat of this request safely (e.g.
  /// each change carries its own id), so it may be retried.
  Future<Object?> post(
    String path,
    Object? body, {
    bool idempotent = false,
    RetryPolicy? retry,
  }) => _send(
    'POST',
    path,
    body: body,
    retry: idempotent ? (retry ?? this.retry) : RetryPolicy.none,
  );

  void close() {
    _http.close(force: true);
    _exchanges.close();
    _retries.close();
  }

  Future<Object?> _send(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    required RetryPolicy retry,
  }) async {
    final uri = baseUrl.replace(path: path, queryParameters: query);
    final payload = body == null ? null : utf8.encode(jsonEncode(body));
    for (var attempt = 1; ; attempt++) {
      final watch = Stopwatch()..start();
      _Reply? reply;
      try {
        if (monitor?.offlineMode ?? false) {
          throw const ApiException(ApiErrorKind.offline, 'Offline mode is on.');
        }
        reply = await _attempt(method, uri, payload);
        final json = await _interpret(reply);
        _record(method, path, attempt, payload, reply, watch, null);
        monitor?.reportReachable();
        return json;
      } on ApiException catch (e) {
        _record(method, path, attempt, payload, reply, watch, e);
        if (e.kind == ApiErrorKind.offline || e.kind == ApiErrorKind.timeout) {
          if (!(monitor?.offlineMode ?? false)) monitor?.reportUnreachable();
        } else {
          monitor?.reportReachable(); // it answered, just not nicely
        }
        final offlineMode = monitor?.offlineMode ?? false;
        if (!e.isRetryable || attempt >= retry.maxAttempts || offlineMode) {
          rethrow;
        }
        var delay = retry.backoff(attempt, _random);
        if (e.retryAfter != null && e.retryAfter! > delay) {
          delay = e.retryAfter!;
        }
        if (!_retries.isClosed) {
          _retries.add(RetryEvent(attempt, retry.maxAttempts, e, delay));
        }
        await _sleep(delay);
      }
    }
  }

  Future<_Reply> _attempt(String method, Uri uri, List<int>? body) async {
    HttpClientRequest? request;
    StreamSubscription<List<int>>? download;
    Future<_Reply> run() async {
      final r = request = await _http.openUrl(method, uri);
      r.headers
        ..set(HttpHeaders.acceptHeader, 'application/json')
        ..set(HttpHeaders.acceptEncodingHeader, 'gzip');
      if (body != null) {
        r.headers.contentType = ContentType.json;
        r.contentLength = body.length;
        r.add(body);
      }
      final res = await r.close();
      final bytes = BytesBuilder(copy: false);
      final done = Completer<void>();
      download = res.listen(
        bytes.add,
        onDone: done.complete,
        onError: done.completeError,
        cancelOnError: true,
      );
      await done.future;
      final raw = bytes.takeBytes();
      return _Reply(
        res.statusCode,
        raw,
        gzipped: res.headers.value(HttpHeaders.contentEncodingHeader) == 'gzip',
        retryAfter: int.tryParse(res.headers.value('retry-after') ?? ''),
      );
    }

    try {
      return await run().timeout(timeouts.response);
    } on TimeoutException {
      // abort() does nothing once the answer has started arriving; cancelling
      // the download closes the connection, so it stops using bandwidth.
      request?.abort();
      unawaited(download?.cancel());
      throw ApiException(
        ApiErrorKind.timeout,
        'No answer within ${timeouts.response.inSeconds} s.',
      );
    } on SocketException catch (e) {
      throw ApiException(
        ApiErrorKind.offline,
        'Could not reach the server (${e.osError?.message ?? e.message}).',
      );
    } on HttpException catch (e) {
      throw ApiException(
        ApiErrorKind.offline,
        'The connection dropped (${e.message}).',
      );
    }
  }

  Future<Object?> _interpret(_Reply reply) async {
    final status = reply.status;
    final ok = status >= 200 && status < 300;
    Object? json;
    try {
      final (decoded, size) = reply.raw.length > backgroundDecodeBytes
          ? await _decodeInBackground(reply.raw, reply.gzipped)
          : _decodeBody(reply.raw, reply.gzipped);
      json = decoded;
      reply.bodyBytes = size;
    } on FormatException {
      // Error pages from proxies are often HTML; there the status says it all.
      if (ok) {
        throw ApiException(
          ApiErrorKind.badResponse,
          'The server sent something that is not JSON.',
          statusCode: status,
        );
      }
    }
    if (ok) return json;
    final message = json is Map && json['error'] != null
        ? 'Server said: ${json['error']}'
        : 'Server answered $status.';
    final retryAfter = reply.retryAfter == null
        ? null
        : Duration(seconds: reply.retryAfter!);
    throw switch (status) {
      429 => ApiException(
        ApiErrorKind.rateLimited,
        message,
        statusCode: status,
        retryAfter: retryAfter,
      ),
      408 => ApiException(ApiErrorKind.timeout, message, statusCode: status),
      >= 500 => ApiException(
        ApiErrorKind.server,
        message,
        statusCode: status,
        retryAfter: retryAfter,
      ),
      _ => ApiException(ApiErrorKind.client, message, statusCode: status),
    };
  }

  void _record(
    String method,
    String path,
    int attempt,
    List<int>? payload,
    _Reply? reply,
    Stopwatch watch,
    ApiException? error,
  ) {
    final log = RequestLog(
      method: method,
      path: path,
      attempt: attempt,
      requestBytes: payload?.length ?? 0,
      wireBytes: reply?.raw.length ?? 0,
      bodyBytes: reply?.bodyBytes ?? 0,
      duration: watch.elapsed,
      statusCode: reply?.status ?? error?.statusCode,
      error: error,
    );
    developer.log(log.toString(), name: 'queue.network');
    if (!_exchanges.isClosed) _exchanges.add(log);
  }
}

class _Reply {
  _Reply(this.status, this.raw, {required this.gzipped, this.retryAfter});
  final int status;
  final List<int> raw;
  final bool gzipped;
  final int? retryAfter;

  /// Size after unzipping; set once decoded.
  int bodyBytes = 0;
}

/// Kept separate so the closure sent to the isolate captures only these two
/// values, never the request or the client.
Future<(Object?, int)> _decodeInBackground(List<int> raw, bool gzipped) =>
    Isolate.run(() => _decodeBody(raw, gzipped));

(Object?, int) _decodeBody(List<int> raw, bool gzipped) {
  final bytes = gzipped ? gzip.decode(raw) : raw;
  return (bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes)), bytes.length);
}
