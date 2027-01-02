/// Coordination between Agent Inbox imports and Google Drive cloud sync.
///
/// Lost-import history (2027-01-02):
/// 1. Agent import and cloud sync both started post-frame on launch.
///    Nothing marked local data dirty, so cloud sync auto-pulled the old
///    Drive backup over the just-imported records (fixed by the
///    local-modified stamp + abort-pull check, PR #3).
/// 2. The retry import landed and the agent snapshot showed correct
///    balances, then the site reverted again: the cloud *backup* file
///    was never updated with the imported data, the abort check only
///    fired when local-changed flipped during a pull (not when local
///    was already dirty at pull start), and reconcile could still
///    restore the pre-import backup over newer local data.
///
/// Contract now (see sync_coordinator.dart for sequencing):
/// 1. Launch order is deterministic: cloud reconcile/pull first, then
///    agent import, then immediate cloud backup upload if records were
///    applied — so local == remote and auto-sync has nothing old to pull.
/// 2. Whoever writes local data outside cloud sync's watchers stamps
///    [cloudSyncLocalModifiedKey] (and Agent Inbox also stamps
///    [lastAgentImportKey]) immediately after applying.
/// 3. A pull must never restore a backup older than the last agent
///    import or older than the local-modified stamp: keep local and
///    upload instead ([decideReconcile]).
/// 4. A pull that finds unsynced local changes at restore time aborts,
///    unless the user explicitly approved overwriting them
///    ([shouldAbortPull]).
library;


/// What a cloud reconcile should do.
enum ReconcileAction {
  /// Nothing to do: local and remote already match.
  synced,

  /// Download the remote backup and restore it locally.
  pull,

  /// Upload local data as the new cloud backup (keep this device).
  upload,

  /// Both sides changed and neither is clearly newer: ask the user.
  conflict,
}

class SyncGuard {
  /// Settings-box key cloud sync uses to detect unsynced local changes.
  /// Must stay in sync with CloudSyncService._localModifiedKey on the
  /// web-version branch.
  static const String cloudSyncLocalModifiedKey = 'cloud_sync_local_modified';

  /// Settings-box key: when Agent Inbox last applied records locally.
  /// A cloud backup modified at or before this time predates the import
  /// and must never be restored over it.
  static const String lastAgentImportKey = 'agent_inbox_last_import_at';

  /// True when a cloud pull must not restore over local data.
  ///
  /// Aborts whenever unsynced local changes exist at restore time —
  /// including when they already existed when the pull started (the
  /// PR #3 check only caught changes appearing mid-download, which let
  /// a pull started against an already-dirty local DB restore the old
  /// backup and delete the dirty stamp). The only exception is a pull
  /// the user explicitly approved knowing it overwrites local changes
  /// ([userApprovedOverwrite], e.g. conflict dialog "pull from Drive"
  /// or manual "Sync latest" after confirmation).
  static bool shouldAbortPull({
    required bool localChangedAtStart,
    required bool localChangedNow,
    bool userApprovedOverwrite = false,
    DateTime? remoteModified,
    DateTime? lastAgentImportAt,
    DateTime? localModified,
  }) {
    if (userApprovedOverwrite) return false;
    if (localChangedNow) return true;
    // Even with a clean stamp, never restore a backup that predates the
    // last agent import or the last local modification.
    if (remoteModified != null) {
      if (lastAgentImportAt != null &&
          !remoteModified.isAfter(lastAgentImportAt)) {
        return true;
      }
      if (localModified != null && localModified.isAfter(remoteModified)) {
        return true;
      }
    }
    return false;
  }

  /// Whether local data counts as unsynced given the stamped
  /// local-modified time and the last successful cloud sync time.
  static bool hasUnsyncedLocalChanges({
    required DateTime? localModified,
    required DateTime? lastCloudSync,
  }) {
    if (localModified == null) return false;
    return lastCloudSync == null || localModified.isAfter(lastCloudSync);
  }

  /// Decide a cloud reconcile. Pure logic; CloudSyncService (web) feeds
  /// it the Drive backup's modified time, the last synced remote time,
  /// the local stamps, and whether local has any user data.
  ///
  /// Rules, in order:
  /// - No remote backup: seed it from local if there is anything.
  /// - Remote backup predates the last agent import: it is the
  ///   pre-import backup — never pull it; upload local if dirty.
  /// - Local modified after the remote backup was written: local is
  ///   newer — keep this device and upload, no conflict prompt (this is
  ///   the agent-import case: import stamps are always after the old
  ///   backup's modified time).
  /// - Remote changed since last sync and local clean: pull.
  /// - Both changed, remote newer: conflict (ask the user).
  /// - Remote unchanged: upload if local dirty, else synced.
  static ReconcileAction decideReconcile({
    required DateTime? remoteModified,
    required DateTime? lastSyncedRemoteModified,
    required DateTime? localModified,
    required DateTime? lastCloudSync,
    required DateTime? lastAgentImportAt,
    required bool localHasUserData,
  }) {
    final localChanged = hasUnsyncedLocalChanges(
      localModified: localModified,
      lastCloudSync: lastCloudSync,
    );

    if (remoteModified == null) {
      return (localHasUserData || localChanged)
          ? ReconcileAction.upload
          : ReconcileAction.synced;
    }

    // Pre-import backup: restoring it would undo the agent import.
    if (lastAgentImportAt != null &&
        !remoteModified.isAfter(lastAgentImportAt)) {
      return localChanged ? ReconcileAction.upload : ReconcileAction.synced;
    }

    // Local data is newer than the remote backup: keep this device.
    final newestLocal = _newest(localModified, lastAgentImportAt);
    if (localChanged &&
        newestLocal != null &&
        newestLocal.isAfter(remoteModified)) {
      return ReconcileAction.upload;
    }

    final remoteChanged = lastSyncedRemoteModified == null ||
        remoteModified
            .isAfter(lastSyncedRemoteModified.add(const Duration(seconds: 1)));

    if (remoteChanged) {
      final firstSync = lastSyncedRemoteModified == null;
      final mustAsk = localChanged || (firstSync && localHasUserData);
      return mustAsk ? ReconcileAction.conflict : ReconcileAction.pull;
    }

    return localChanged ? ReconcileAction.upload : ReconcileAction.synced;
  }

  static DateTime? _newest(DateTime? a, DateTime? b) {
    if (a == null) return b;
    if (b == null) return a;
    return a.isAfter(b) ? a : b;
  }
}
