import 'package:flutter_test/flutter_test.dart';
import 'package:smart_wallet/services/sync_coordinator.dart';
import 'package:smart_wallet/services/sync_guard.dart';

void main() {
  tearDown(() {
    SyncCoordinator.cloudReconcileHook = null;
    SyncCoordinator.cloudUploadHook = null;
    SyncCoordinator.resetForTest();
  });

  group('SyncCoordinator.launchSync ordering', () {
    test('cloud reconcile, then import, then backup upload', () async {
      final order = <String>[];
      SyncCoordinator.cloudReconcileHook = () async => order.add('reconcile');
      SyncCoordinator.cloudUploadHook = () async => order.add('upload');
      final applied = await SyncCoordinator.launchSync(
        agentImport: () async {
          order.add('import');
          return 6;
        },
      );
      expect(applied, 6);
      expect(order, ['reconcile', 'import', 'upload']);
    });

    test('no backup upload when nothing applied', () async {
      final order = <String>[];
      SyncCoordinator.cloudReconcileHook = () async => order.add('reconcile');
      SyncCoordinator.cloudUploadHook = () async => order.add('upload');
      await SyncCoordinator.launchSync(
        agentImport: () async {
          order.add('import');
          return 0;
        },
      );
      expect(order, ['reconcile', 'import']);
    });

    test('no hooks wired (main/native): import only', () async {
      var imported = false;
      final applied = await SyncCoordinator.launchSync(
        agentImport: () async {
          imported = true;
          return 2;
        },
      );
      expect(imported, isTrue);
      expect(applied, 2);
    });

    test('concurrent calls coalesce instead of racing', () async {
      var imports = 0;
      Future<int> slowImport() async {
        imports++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return 1;
      }

      final results = await Future.wait([
        SyncCoordinator.launchSync(agentImport: slowImport),
        SyncCoordinator.launchSync(agentImport: slowImport),
      ]);
      expect(imports, 1);
      expect(results, [1, 1]);
    });
  });

  group('SyncCoordinator.agentSync (manual Sync now)', () {
    test('import then backup upload, no initial pull', () async {
      final order = <String>[];
      SyncCoordinator.cloudReconcileHook = () async => order.add('reconcile');
      SyncCoordinator.cloudUploadHook = () async => order.add('upload');
      await SyncCoordinator.agentSync(
        agentImport: () async {
          order.add('import');
          return 3;
        },
      );
      expect(order, ['import', 'upload']);
    });
  });

  group('SyncGuard.decideReconcile', () {
    final remoteOld = DateTime(2027, 1, 2, 10, 0);
    final importAt = DateTime(2027, 1, 2, 21, 29);

    test('pre-import backup is never pulled after an agent import', () {
      // Second lost import: backup modified 10:00, import 21:29,
      // local dirty. Must upload local, not pull/conflict.
      expect(
        SyncGuard.decideReconcile(
          remoteModified: remoteOld,
          lastSyncedRemoteModified: null,
          localModified: importAt,
          lastCloudSync: null,
          lastAgentImportAt: importAt,
          localHasUserData: true,
        ),
        ReconcileAction.upload,
      );
    });

    test('local newer than remote backup: keep device, upload', () {
      expect(
        SyncGuard.decideReconcile(
          remoteModified: remoteOld,
          lastSyncedRemoteModified: remoteOld,
          localModified: importAt,
          lastCloudSync: remoteOld,
          lastAgentImportAt: null,
          localHasUserData: true,
        ),
        ReconcileAction.upload,
      );
    });

    test('remote newer and local clean: pull', () {
      expect(
        SyncGuard.decideReconcile(
          remoteModified: importAt,
          lastSyncedRemoteModified: remoteOld,
          localModified: null,
          lastCloudSync: remoteOld,
          lastAgentImportAt: null,
          localHasUserData: true,
        ),
        ReconcileAction.pull,
      );
    });

    test('both changed, remote newer: conflict', () {
      expect(
        SyncGuard.decideReconcile(
          remoteModified: importAt.add(const Duration(hours: 1)),
          lastSyncedRemoteModified: remoteOld,
          localModified: importAt,
          lastCloudSync: remoteOld,
          lastAgentImportAt: null,
          localHasUserData: true,
        ),
        ReconcileAction.conflict,
      );
    });

    test('remote unchanged, local clean: synced', () {
      expect(
        SyncGuard.decideReconcile(
          remoteModified: remoteOld,
          lastSyncedRemoteModified: remoteOld,
          localModified: null,
          lastCloudSync: remoteOld,
          lastAgentImportAt: null,
          localHasUserData: true,
        ),
        ReconcileAction.synced,
      );
    });

    test('no remote backup: seed from local', () {
      expect(
        SyncGuard.decideReconcile(
          remoteModified: null,
          lastSyncedRemoteModified: null,
          localModified: null,
          lastCloudSync: null,
          lastAgentImportAt: null,
          localHasUserData: true,
        ),
        ReconcileAction.upload,
      );
    });
  });

  group('SyncGuard.shouldAbortPull (strengthened)', () {
    test('aborts when local was already dirty at pull start', () {
      expect(
        SyncGuard.shouldAbortPull(
          localChangedAtStart: true,
          localChangedNow: true,
        ),
        isTrue,
      );
    });

    test('user-approved overwrite is allowed', () {
      expect(
        SyncGuard.shouldAbortPull(
          localChangedAtStart: true,
          localChangedNow: true,
          userApprovedOverwrite: true,
        ),
        isFalse,
      );
    });

    test('aborts restoring a backup older than last agent import', () {
      expect(
        SyncGuard.shouldAbortPull(
          localChangedAtStart: false,
          localChangedNow: false,
          remoteModified: DateTime(2027, 1, 2, 10, 0),
          lastAgentImportAt: DateTime(2027, 1, 2, 21, 29),
        ),
        isTrue,
      );
    });

    test('allows pull of a backup newer than last import, local clean', () {
      expect(
        SyncGuard.shouldAbortPull(
          localChangedAtStart: false,
          localChangedNow: false,
          remoteModified: DateTime(2027, 1, 2, 22, 0),
          lastAgentImportAt: DateTime(2027, 1, 2, 21, 29),
        ),
        isFalse,
      );
    });
  });
}
