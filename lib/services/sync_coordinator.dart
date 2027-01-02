library;

import 'dart:async';

/// Deterministic sequencing between cloud-backup sync and Agent Inbox
/// imports.
///
/// Why this exists (2027-01-02, second lost import): cloud sync and the
/// agent import both started post-frame on launch, in parallel. Even
/// after the local-modified stamp (PR #3), the cloud backup file itself
/// was never updated with the imported data, so a later reconcile could
/// still restore the pre-import backup over the newer local database.
///
/// The only safe order is:
///   1. cloud reconcile/pull first (remote newer + local clean -> pull),
///   2. agent inbox import,
///   3. if records were applied, immediately upload the cloud backup so
///      local == remote and no later auto-sync can pull the old backup.
///
/// This class is platform-agnostic: main has no CloudSyncService (that
/// lives on the web-version branch), so the web build wires
/// [cloudReconcileHook] / [cloudUploadHook] at startup (see PR body).
/// With no hooks set (native/main), launch sync is just the agent import,
/// exactly as before.
class SyncCoordinator {
  SyncCoordinator._();

  /// Web wiring: initial cloud reconcile (may pull a newer backup).
  static Future<void> Function()? cloudReconcileHook;

  /// Web wiring: upload the cloud backup now ("Upload to Drive").
  static Future<void> Function()? cloudUploadHook;

  static Future<int>? _running;

  /// Launch / resume sequence: cloud reconcile, then agent import, then
  /// cloud backup upload if anything was applied. Concurrent calls
  /// coalesce onto the in-flight run instead of racing it.
  /// [agentImport] returns how many records were applied.
  static Future<int> launchSync({
    required Future<int> Function() agentImport,
  }) {
    return _coalesce(() async {
      final reconcile = cloudReconcileHook;
      if (reconcile != null) await reconcile();
      final applied = await agentImport();
      if (applied > 0) await _uploadIfWired();
      return applied;
    });
  }

  /// Manual "Sync now" sequence: agent import, then cloud backup upload
  /// if anything was applied. No initial pull — the user asked for the
  /// inbox, and local data is what the import builds on.
  static Future<int> agentSync({
    required Future<int> Function() agentImport,
  }) {
    return _coalesce(() async {
      final applied = await agentImport();
      if (applied > 0) await _uploadIfWired();
      return applied;
    });
  }

  static Future<void> _uploadIfWired() async {
    final upload = cloudUploadHook;
    if (upload != null) await upload();
  }

  static Future<int> _coalesce(Future<int> Function() run) {
    final running = _running;
    if (running != null) return running;
    final future = run().whenComplete(() => _running = null);
    _running = future;
    return future;
  }

  /// Test hook: forget any in-flight run.
  static void resetForTest() => _running = null;
}
