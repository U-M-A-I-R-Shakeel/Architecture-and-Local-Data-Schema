/// How the mock server makes the network behave.
///
/// Numbers are rough but realistic. 2G is GPRS/EDGE: about 40 kbit/s
/// (≈5 KB/s), round trips around a second, and a fair share of requests that
/// fail or never answer.
class NetworkProfile {
  const NetworkProfile({
    required this.name,
    required this.label,
    this.minLatency = Duration.zero,
    this.maxLatency = Duration.zero,
    this.bytesPerSecond,
    this.failureRate = 0,
    this.hangRate = 0,
    this.offline = false,
  });

  /// Id used in the dev API: `wifi`, `3g`, `2g`, `offline`.
  final String name;

  /// For people: "Wi-Fi", "3G", ...
  final String label;

  /// Extra delay before each response starts (picked between the two).
  final Duration minLatency, maxLatency;

  /// Download speed; `null` means unlimited.
  final int? bytesPerSecond;

  /// Share of requests answered with "503 Service Unavailable" or a dropped
  /// connection (half each).
  final double failureRate;

  /// Share of requests that never get an answer (the client must time out).
  final double hangRate;

  /// Every connection is dropped straight away, like having no signal.
  final bool offline;

  static const wifi = NetworkProfile(
    name: 'wifi',
    label: 'Wi-Fi',
    minLatency: Duration(milliseconds: 20),
    maxLatency: Duration(milliseconds: 60),
  );

  static const threeG = NetworkProfile(
    name: '3g',
    label: '3G',
    minLatency: Duration(milliseconds: 150),
    maxLatency: Duration(milliseconds: 400),
    bytesPerSecond: 100 * 1024,
    failureRate: 0.02,
  );

  static const twoG = NetworkProfile(
    name: '2g',
    label: '2G',
    minLatency: Duration(milliseconds: 600),
    maxLatency: Duration(milliseconds: 1500),
    bytesPerSecond: 5 * 1024,
    failureRate: 0.10,
    hangRate: 0.05,
  );

  static const noConnection = NetworkProfile(
    name: 'offline',
    label: 'Offline',
    offline: true,
  );

  static const all = [wifi, threeG, twoG, noConnection];

  static NetworkProfile byName(String name) => all.firstWhere(
    (p) => p.name == name,
    orElse: () => throw ArgumentError.value(name, 'name', 'unknown profile'),
  );

  /// The same profile with every delay multiplied by [factor]. Tests use a
  /// small factor to run 2G behaviour (failures, hangs) in milliseconds.
  NetworkProfile scaled(double factor) => NetworkProfile(
    name: name,
    label: label,
    minLatency: minLatency * factor,
    maxLatency: maxLatency * factor,
    bytesPerSecond: bytesPerSecond == null
        ? null
        : (bytesPerSecond! / factor).round(),
    failureRate: failureRate,
    hangRate: hangRate,
    offline: offline,
  );

  @override
  String toString() => 'NetworkProfile($name)';
}
