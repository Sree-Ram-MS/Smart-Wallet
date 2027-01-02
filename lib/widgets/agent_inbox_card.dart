import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme/app_colors.dart';
import '../providers/providers.dart';
import '../services/agent_inbox_service.dart';

/// Settings card for the Drive Agent Inbox ("Connect Muse").
///
/// Lets the user generate/revoke the agent API key, see sync status, and
/// trigger a manual sync. The raw key is shown exactly once, right after
/// generation.
class AgentInboxCard extends ConsumerStatefulWidget {
  const AgentInboxCard({super.key});

  @override
  ConsumerState<AgentInboxCard> createState() => _AgentInboxCardState();
}

class _AgentInboxCardState extends ConsumerState<AgentInboxCard> {
  bool _busy = false;

  AgentInboxStatus get _status => AgentInboxService.status();

  void _snack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(message),
        backgroundColor: isError ? AppColors.expense : null,
      ),
    );
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } on AgentInboxException catch (e) {
      _snack(e.message, isError: true);
    } catch (e) {
      _snack('Something went wrong: $e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connectGoogle() async {
    await _run(() async {
      final success =
          await ref.read(userProvider.notifier).connectGoogleAccount();
      if (!success) {
        _snack('Failed to connect Google account. Please try again.',
            isError: true);
      }
    });
  }

  Future<void> _generateKey({required bool regenerate}) async {
    if (regenerate) {
      final confirmed = await _confirm(
        title: 'Regenerate API key?',
        body:
            'The old pairing key stops working immediately. Records '
            'signed with it will no longer be accepted.',
        confirmLabel: 'Regenerate',
      );
      if (!confirmed) return;
    }
    await _run(() async {
      final key = await AgentInboxService.connectAndGenerateKey();
      if (!mounted) return;
      await _showKeyOnce(key);
    });
  }

  Future<void> _syncNow() async {
    await _run(() async {
      final result = await AgentInboxService.syncNowAndUploadBackup();
      refreshAllData(ref);
      _snack('Agent Inbox sync: ${result.summary}');
    });
  }

  Future<void> _revoke() async {
    final confirmed = await _confirm(
      title: 'Revoke Agent Inbox access?',
      body:
          'Muse will no longer be able to add records. The inbox and '
          'snapshot files stay in your Google Drive; only the key on this '
          'device is removed.',
      confirmLabel: 'Revoke',
    );
    if (!confirmed) return;
    await _run(() async {
      await AgentInboxService.revoke();
      _snack('Agent Inbox disconnected.');
    });
  }

  Future<bool> _confirm({
    required String title,
    required String body,
    required String confirmLabel,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  Future<void> _showKeyOnce(String key) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Your Agent API key'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'This key identifies your Muse pairing. It is shown only '
              'once — if you lose it, regenerate a new one. Records are '
              'authorized by write access to your Google Drive inbox.',
            ),
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.primary.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
              ),
              child: SelectableText(
                key,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton.icon(
            icon: const Icon(Icons.copy_rounded, size: 18),
            label: const Text('Copy'),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: key));
              if (ctx.mounted) {
                ScaffoldMessenger.of(ctx).showSnackBar(
                  const SnackBar(
                    behavior: SnackBarBehavior.floating,
                    content: Text('API key copied.'),
                  ),
                );
              }
            },
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  String _formatDateTime(DateTime? value) {
    if (value == null) return 'Never';
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final user = ref.watch(userProvider);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final secondary =
        isDark ? AppColors.darkTextSecondary : AppColors.lightTextSecondary;
    final status = _status;
    final isGuest = user?.isGuest ?? true;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.smart_toy_rounded,
                    color: AppColors.primary, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Connect Muse (Agent Inbox)',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (status.connected)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: AppColors.income.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: const Text(
                      'Connected',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: AppColors.income,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Let Muse add debts, transactions, and planned payments for '
              'you. Records arrive in a Google Drive inbox file (only '
              'your Google account can write it) and are imported when '
              'the app opens or when you sync.',
              style: TextStyle(fontSize: 12, color: secondary, height: 1.35),
            ),
            const SizedBox(height: 14),
            if (isGuest) ...[
              Text(
                'Connect your Google account first — the inbox lives in '
                'your Google Drive.',
                style: TextStyle(fontSize: 12.5, color: secondary),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  icon: const Icon(Icons.login_rounded, size: 18),
                  label: const Text('Connect with Google'),
                  onPressed: _busy ? null : _connectGoogle,
                ),
              ),
            ] else if (!status.connected) ...[
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  icon: _busy
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.key_rounded, size: 18),
                  label: const Text('Generate API key & connect'),
                  onPressed:
                      _busy ? null : () => _generateKey(regenerate: false),
                ),
              ),
            ] else ...[
              _statusRow('Account', status.ownerEmail ?? '—', secondary),
              _statusRow(
                  'Last sync', _formatDateTime(status.lastSyncAt), secondary),
              _statusRow('Pending records', '${status.pendingCount}', secondary),
              if (status.lastResult != null)
                _statusRow('Last result', status.lastResult!, secondary),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  icon: _busy
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.sync_rounded, size: 18),
                  label: const Text('Sync now'),
                  onPressed: _busy ? null : _syncNow,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('Regenerate key'),
                      onPressed:
                          _busy ? null : () => _generateKey(regenerate: true),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.block_rounded,
                          size: 18, color: AppColors.expense),
                      label: const Text(
                        'Revoke',
                        style: TextStyle(color: AppColors.expense),
                      ),
                      onPressed: _busy ? null : _revoke,
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _statusRow(String label, String value, Color secondary) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 130,
            child: Text(label, style: TextStyle(fontSize: 12.5, color: secondary)),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}
