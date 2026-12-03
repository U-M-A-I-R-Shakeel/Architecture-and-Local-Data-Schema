import 'package:flutter_test/flutter_test.dart';
import 'package:queue_system/core/network/network_monitor.dart';

void main() {
  test(
    'when unreachable, checks again at growing intervals until back',
    () async {
      final monitor = NetworkMonitor(
        minProbeDelay: const Duration(milliseconds: 20),
        maxProbeDelay: const Duration(milliseconds: 80),
      );
      addTearDown(monitor.dispose);
      final probeTimes = <DateTime>[];
      var serverUp = false;
      monitor.probe = () async {
        probeTimes.add(DateTime.now());
        if (serverUp) {
          monitor.reportReachable();
        } else {
          monitor.reportUnreachable();
          throw Exception('down');
        }
      };
      var backOnline = 0;
      monitor.onBackOnline.listen((_) => backOnline++);

      monitor.reportUnreachable();
      expect(monitor.reachability, Reachability.offline);
      expect(monitor.isOnline, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(probeTimes.length, inInclusiveRange(3, 7));
      final gaps = [
        for (var i = 1; i < probeTimes.length; i++)
          probeTimes[i].difference(probeTimes[i - 1]),
      ];
      // 40 ms, 80 ms, then capped at 80 ms.
      expect(
        gaps.first,
        greaterThanOrEqualTo(const Duration(milliseconds: 35)),
      );
      expect(gaps.last, lessThan(const Duration(milliseconds: 150)));

      serverUp = true;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(monitor.reachability, Reachability.online);
      expect(backOnline, 1);
      final probes = probeTimes.length;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(probeTimes.length, probes, reason: 'no checks once online');
    },
  );

  test(
    'Offline mode: no checks, and switching it off counts as back online',
    () async {
      final monitor = NetworkMonitor(
        minProbeDelay: const Duration(milliseconds: 10),
      );
      addTearDown(monitor.dispose);
      var probes = 0;
      monitor.probe = () async => probes++;
      var backOnline = 0;
      monitor.onBackOnline.listen((_) => backOnline++);

      monitor.offlineMode = true;
      monitor.reportUnreachable(); // ignored in Offline mode
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(probes, 0);
      expect(monitor.isOnline, isFalse);

      monitor.offlineMode = false;
      await pumpEventQueue();
      expect(backOnline, 1);
      expect(monitor.isOnline, isTrue);
    },
  );
}
