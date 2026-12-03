import 'package:flutter/material.dart';

import '../../../../core/network/network_monitor.dart';
import '../../data/remote/network_profile.dart';
import '../../data/sync/queue_sync_service.dart';
import '../../data/sync/sync_status.dart';
import '../demo_controller.dart';
import 'format.dart';

/// The network monitor's panel: Offline mode switch, the simulated network
/// (demo), reachability, and the size and time of the last sync.
class NetworkSheet extends StatelessWidget {
  const NetworkSheet({
    super.key,
    required this.monitor,
    required this.sync,
    this.demo,
  });

  final NetworkMonitor monitor;
  final QueueSyncService sync;
  final DemoController? demo;

  static Future<void> show(
    BuildContext context, {
    required NetworkMonitor monitor,
    required QueueSyncService sync,
    DemoController? demo,
  }) => showModalBottomSheet(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => NetworkSheet(monitor: monitor, sync: sync, demo: demo),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([monitor, sync.status, ?demo]),
      builder: (context, _) {
        final s = sync.status.value;
        final p = s.lastPayload;
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              Text('Network', style: theme.textTheme.titleLarge),
              SwitchListTile(
                key: const ValueKey('offline-mode'),
                contentPadding: EdgeInsets.zero,
                title: const Text('Offline mode'),
                subtitle: const Text(
                  'Send nothing. The app keeps working from this phone, and '
                  'your changes go out when you switch back.',
                ),
                value: monitor.offlineMode,
                onChanged: (on) => monitor.offlineMode = on,
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(monitor.isOnline ? Icons.wifi : Icons.wifi_off),
                title: Text(_reachability()),
              ),
              if (demo != null) ...[
                const Divider(),
                Text(
                  'Simulated network (mock server)',
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
                SegmentedButton<NetworkProfile>(
                  key: const ValueKey('network-profile'),
                  segments: [
                    for (final n in NetworkProfile.all)
                      ButtonSegment(
                        value: n,
                        label: Text(n.offline ? 'No signal' : n.label),
                      ),
                  ],
                  selected: {demo!.profile},
                  onSelectionChanged: (v) => demo!.setProfile(v.single),
                ),
                const SizedBox(height: 4),
                Text(
                  _describe(demo!.profile),
                  style: theme.textTheme.bodySmall,
                ),
              ],
              const Divider(),
              Text('Last sync', style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              if (p == null)
                const Text('Not synced yet.')
              else ...[
                _Row('Kind', p.fullSync ? 'Full (first sync)' : 'Changes only'),
                _Row('Requests', '${p.requests} (retries included)'),
                _Row('Sent', formatBytes(p.requestBytes)),
                _Row(
                  'Received',
                  '${formatBytes(p.wireBytes)} '
                      '(${formatBytes(p.bodyBytes)} before gzip)',
                ),
                _Row(
                  'Data',
                  '${p.changesSent} change(s) up · ${p.officesReceived} '
                      'office(s), ${p.ticketsReceived} ticket(s) down',
                ),
                _Row(
                  'Time',
                  '${(p.duration.inMilliseconds / 1000).toStringAsFixed(1)} s',
                ),
                if (s.lastSuccess != null)
                  _Row('At', QueueFormat.hhmm(s.lastSuccess!)),
              ],
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const ValueKey('sync-now'),
                onPressed: s.phase == SyncPhase.syncing ? null : sync.syncNow,
                icon: const Icon(Icons.sync),
                label: Text(
                  s.phase == SyncPhase.syncing ? 'Syncing…' : 'Sync now',
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  String _reachability() {
    if (monitor.offlineMode) return 'Offline mode: nothing is sent';
    return switch (monitor.reachability) {
      Reachability.online => 'Server reachable',
      Reachability.unknown => 'Not checked yet',
      Reachability.offline =>
        monitor.nextProbeAt == null
            ? 'Server unreachable'
            : 'Server unreachable · checking again at '
                  '${QueueFormat.hhmm(monitor.nextProbeAt!)}',
    };
  }

  static String _describe(NetworkProfile n) {
    if (n.offline) return 'Every connection is dropped, like no signal.';
    final speed = n.bytesPerSecond == null
        ? 'full speed'
        : '${formatBytes(n.bytesPerSecond!)}/s';
    final delay =
        '${n.minLatency.inMilliseconds}–${n.maxLatency.inMilliseconds} ms';
    final faults = n.failureRate + n.hangRate == 0
        ? 'no failures'
        : '${((n.failureRate + n.hangRate) * 100).round()}% of requests '
              'fail or hang';
    return '$speed, $delay delay, $faults.';
  }
}

class _Row extends StatelessWidget {
  const _Row(this.label, this.value);
  final String label, value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 90,
          child: Text(label, style: Theme.of(context).textTheme.bodySmall),
        ),
        Expanded(child: Text(value)),
      ],
    ),
  );
}
