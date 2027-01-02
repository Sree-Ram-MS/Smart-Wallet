import 'package:flutter_test/flutter_test.dart';
import 'package:smart_wallet/services/sync_guard.dart';

void main() {
  group('SyncGuard.shouldAbortPull', () {
    test('aborts when local changes appear during the pull', () {
      // The 2027-01-02 race: cloud sync started with a clean local DB,
      // Agent Inbox imported records while the backup downloaded.
      expect(
        SyncGuard.shouldAbortPull(
          localChangedAtStart: false,
          localChangedNow: true,
        ),
        isTrue,
      );
    });

    test('allows pull when local stays clean', () {
      expect(
        SyncGuard.shouldAbortPull(
          localChangedAtStart: false,
          localChangedNow: false,
        ),
        isFalse,
      );
    });

    test('does not abort a pull the user already approved with local changes',
        () {
      expect(
        SyncGuard.shouldAbortPull(
          localChangedAtStart: true,
          localChangedNow: true,
          userApprovedOverwrite: true,
        ),
        isFalse,
      );
    });

    test('aborts when local was already dirty at pull start (no approval)',
        () {
      // Second lost import: PR #3 only aborted on a clean->dirty flip.
      expect(
        SyncGuard.shouldAbortPull(
          localChangedAtStart: true,
          localChangedNow: true,
        ),
        isTrue,
      );
    });
  });

  group('SyncGuard.hasUnsyncedLocalChanges', () {
    final sync = DateTime(2027, 1, 2, 10, 42);

    test('agent import stamped after last cloud sync counts as unsynced', () {
      expect(
        SyncGuard.hasUnsyncedLocalChanges(
          localModified: sync.add(const Duration(minutes: 1)),
          lastCloudSync: sync,
        ),
        isTrue,
      );
    });

    test('no stamp means no unsynced changes', () {
      expect(
        SyncGuard.hasUnsyncedLocalChanges(
          localModified: null,
          lastCloudSync: sync,
        ),
        isFalse,
      );
    });

    test('stamp older than last sync is already synced', () {
      expect(
        SyncGuard.hasUnsyncedLocalChanges(
          localModified: sync.subtract(const Duration(minutes: 1)),
          lastCloudSync: sync,
        ),
        isFalse,
      );
    });
  });

  test('cloud sync local-modified key is stable', () {
    expect(SyncGuard.cloudSyncLocalModifiedKey, 'cloud_sync_local_modified');
  });
}
