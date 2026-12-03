import 'package:flutter/material.dart';

import '../../data/sync/sync_status.dart';
import 'format.dart';

/// One line at the top of the dashboard saying how fresh the data is and
/// what the network is doing, in plain words. Tap to sync now.
class SyncStatusBanner extends StatelessWidget {
  const SyncStatusBanner({super.key, required this.status, this.onTap});

  final SyncStatus status;
  final VoidCallback? onTap;

  static String _changes(int n) => n == 1 ? '1 change' : '$n changes';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final s = status;
    final last = s.lastSuccess == null
        ? ''
        : ' Last updated ${QueueFormat.hhmm(s.lastSuccess!)}.';
    final waiting = s.pending == 0
        ? ''
        : ' ${_changes(s.pending)} saved on this phone will be sent '
              'automatically.';

    final (IconData? icon, String text, Color background) = switch (s.phase) {
      SyncPhase.syncing when s.retryAttempt != null => (
        null,
        'Weak connection, trying again '
            '(${s.retryAttempt! + 1} of ${s.retryMax})…',
        scheme.tertiaryContainer,
      ),
      SyncPhase.syncing => (
        null,
        s.pending > 0 ? 'Sending your changes…' : 'Updating…',
        scheme.secondaryContainer,
      ),
      SyncPhase.upToDate => (
        Icons.cloud_done_outlined,
        'Up to date · ${QueueFormat.hhmm(s.lastSuccess!)}.$waiting',
        scheme.secondaryContainer,
      ),
      SyncPhase.offline => (
        Icons.cloud_off_outlined,
        'No connection. Showing saved data.$last$waiting',
        scheme.errorContainer,
      ),
      SyncPhase.offlineMode => (
        Icons.airplanemode_active,
        'Offline mode is on. Everything here is saved on this phone.'
            '$waiting',
        scheme.surfaceContainerHighest,
      ),
      SyncPhase.error => (
        Icons.warning_amber_rounded,
        'Couldn\'t update: ${s.message ?? 'server problem'}. '
            'Will try again.$last$waiting',
        scheme.errorContainer,
      ),
      SyncPhase.idle => (
        Icons.phone_android,
        'Works offline: everything here is saved on this phone.',
        scheme.secondaryContainer,
      ),
    };

    return Semantics(
      liveRegion: true,
      button: onTap != null,
      hint: onTap == null ? null : 'Update now',
      child: Material(
        key: const ValueKey('sync-banner'),
        color: background,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                if (icon != null)
                  Icon(icon)
                else
                  const SizedBox.square(
                    dimension: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    text,
                    key: const ValueKey('sync-banner-text'),
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
