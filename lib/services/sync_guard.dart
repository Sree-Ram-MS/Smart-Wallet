/// Coordination between Agent Inbox imports and Google Drive cloud sync.
///
/// Root cause of the 2027-01-02 lost import: Agent Inbox sync and cloud
/// sync both start post-frame on launch. The agent applied its records,
/// but nothing marked the local database as having unsynced changes
/// (cloud sync's Hive watchers may not be registered yet, and its
/// initial reconcile may already be in flight). Cloud sync therefore
/// saw "remote changed, local unchanged" and auto-pulled the old Drive
/// backup, restoring it over the just-imported records — while the
/// inbox already showed them processed, so they never re-imported.
///
/// Fix contract:
/// 1. Whoever writes local data outside cloud sync's watchers (Agent
///    Inbox) must stamp [cloudSyncLocalModifiedKey] in the settings box
///    immediately after applying, before any further network awaits.
/// 2. Cloud sync must re-check for local changes after downloading a
///    remote backup and before restoring it; if local data changed
///    during the pull, the restore must be aborted (see
///    [shouldAbortPull]) and the local changes uploaded / surfaced as
///    a conflict instead of being silently overwritten.
class SyncGuard {
  /// Settings-box key cloud sync uses to detect unsynced local changes.
  /// Must stay in sync with CloudSyncService._localModifiedKey on the
  /// web-version branch.
  static const String cloudSyncLocalModifiedKey = 'cloud_sync_local_modified';

  /// True when a cloud pull that started with [localChangedAtStart]
  /// must not restore over local data because local changes appeared
  /// (or were already present) by the time the download finished.
  static bool shouldAbortPull({
    required bool localChangedAtStart,
    required bool localChangedNow,
  }) {
    return localChangedNow && !localChangedAtStart;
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
}
